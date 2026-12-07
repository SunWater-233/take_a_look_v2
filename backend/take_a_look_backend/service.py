from __future__ import annotations

import math
import threading
import time
from collections.abc import Callable, Mapping
from enum import Enum
from pathlib import Path

from take_a_look_backend.backends.j_scope_rtt import JScopeRttBackend
from take_a_look_backend.backends.target_backend import TargetBackend, capabilities_for_connection
from take_a_look_backend.backends.pyocd_memory import PyOcdConnectionConfig, PyOcdMemoryBackend
from take_a_look_backend.backends.rtt_plus import JScopeRttPlusBackend
from take_a_look_backend.backends.remote_backend import CONNECTION_KINDS, REMOTE_DEFAULTS, RemoteMemoryBackend
from take_a_look_backend.backends.ember_transport import EmberError
from take_a_look_backend.backends.ember_pairing import PairingManager
from take_a_look_backend.models import SymbolInfo, WatchedVariable, json_value
from take_a_look_backend.protocol import EventName, PROTOCOL_VERSION, ProtocolError, RpcMethod
from take_a_look_backend.services.sampling import SamplingServiceMixin
from take_a_look_backend.services.acquisition_clock import AcquisitionClock
from take_a_look_backend.services.sample_pipeline import SamplePipeline
from take_a_look_backend.services.recording import RawRecording, export_recording_csv
from take_a_look_backend.services.debug_info import DebugInfoIndex, load_debug_info_from_elf
from take_a_look_backend.services.debug_session import DebugSession, SOURCE_STEP_ACTIONS
from take_a_look_backend.services.symbols import load_symbols_from_elf
from take_a_look_backend.services.source_project import default_config, normalize_config, project_snapshot
from take_a_look_backend.services.firmware import FirmwareImage, FirmwareServiceMixin
from take_a_look_backend.services.firmware_watch import FirmwareWatcher
from take_a_look_backend.services.source_tasks import SourceTasks
from take_a_look_backend.services.target_catalog import TargetCatalog
from take_a_look_backend.services.online_packs import OnlinePacks
from take_a_look_backend.services.freertos import FreeRtosInspector
from take_a_look_backend.services.freertos_service import FreeRtosServiceMixin
from take_a_look_backend.backends.rtt_session import RttSessionManager


EventSink = Callable[[EventName, object], None]
SymbolLoader = Callable[..., list[SymbolInfo]]
DebugInfoLoader = Callable[..., DebugInfoIndex]


class _DisconnectReason(Enum):
    USER = "user"
    LOST = "lost"
    CONNECT_FAILED = "connect_failed"
    SHUTDOWN = "shutdown"


class BackendService(SamplingServiceMixin, FreeRtosServiceMixin, FirmwareServiceMixin):
    """Owns hardware state and exposes it through a small command surface.

    pyOCD access is serialized by ``_lock``. The sampler runs on one worker
    thread so blocking a probe never blocks JSON-RPC input or Flutter's UI.
    """

    def __init__(
        self,
        event_sink: EventSink,
        *,
        memory_backend: TargetBackend | None = None,
        normal_rtt_backend: JScopeRttBackend | None = None,
        plus_rtt_backend: JScopeRttPlusBackend | None = None,
        symbol_loader: SymbolLoader = load_symbols_from_elf,
        debug_info_loader: DebugInfoLoader = load_debug_info_from_elf,
        remote_backend_factory: Callable[..., TargetBackend] = RemoteMemoryBackend,
        recording_directory: Path | None = None,
        target_directory: Path | None = None,
        bundled_target_directory: Path | None = None,
        monotonic_clock: Callable[[], float] | None = None,
    ) -> None:
        self._emit_event = event_sink
        self._local_memory = PyOcdMemoryBackend() if memory_backend is None else memory_backend
        self._memory: TargetBackend = self._local_memory
        self._remote_backend_factory = remote_backend_factory
        self._rtt_sessions = RttSessionManager()
        self._normal_rtt = normal_rtt_backend or JScopeRttBackend(self._rtt_sessions)
        self._plus_rtt = plus_rtt_backend or JScopeRttPlusBackend(self._rtt_sessions)
        self._freertos = FreeRtosInspector()
        self._freertos_snapshot: dict = {}
        self._freertos_enabled = False
        self._freertos_watch_identity = {}
        self._freertos_rate = 2.0
        self._freertos_tick_hz: int | None = None
        self._next_freertos_at = 0.0
        self._symbol_loader = symbol_loader
        self._debug_info_loader = debug_info_loader
        self._lock = threading.RLock()
        self._connection_lock = threading.RLock()
        self._control_lock = threading.Lock()
        self._control_count = 0
        self._controls_idle = threading.Event()
        self._controls_idle.set()
        self._closed = False
        self._wake = threading.Event()
        self._shutdown = threading.Event()
        self._sampler = threading.Thread(target=self._sampling_loop, name="tal-sampler", daemon=True)

        self._connection_status = "disconnected"
        self._probe_type = "自动发现任意探针"
        self._targets = TargetCatalog(target_directory, bundled_directory=bundled_target_directory)
        self._online_packs = OnlinePacks(self._targets, self._publish_target_state)
        self._target_name = str(self._targets.selected["name"])
        self._swd_clock = "4 MHz"
        self._swd_frequency_hz = _parse_frequency_hz(self._swd_clock)
        self._serial_number = ""
        self._connection_kind = "local"
        self._remote_config = dict(REMOTE_DEFAULTS)
        self._ember_pairing = PairingManager()
        self._sample_rate_hz = 50.0
        self._memory_overclock = False
        self._monitor_rate_hz = 10.0
        self._monitor_schedule_revision = 0
        self._latest_rtt_values: dict[str, tuple[object, int]] = {}
        self._rtt_sample_rate_hz = 1000.0
        self._sampling_paused = False
        self._rtt_enabled = False
        self._rtt_protocol = "normal"
        self._rtt_control_block_address: int | None = None
        self._firmware = {"status": "empty", "revision": 0, "fingerprint": ""}
        self._firmware_lock = threading.RLock()
        self._acquisition_clock = AcquisitionClock(monotonic_clock or time.perf_counter)
        self._last_sample_seconds = 0.0
        self._symbols: dict[str, SymbolInfo] = {}
        self._symbol_cache: tuple[bytes, FirmwareImage] | None = None
        self.last_symbol_load_timings: dict[str, float | bool] = {}
        self._watches: dict[str, WatchedVariable] = {}
        self._capture_source = None
        self._capture_source_count = -1
        self._capture_symbols: tuple[SymbolInfo, ...] = ()
        self._recording = RawRecording(recording_directory)
        self._pipeline = SamplePipeline(self._recording, self._emit, self._recording_failed, self._wake)
        self._perf_window_started_at = time.perf_counter()
        self._last_perf_at = self._perf_window_started_at
        self._last_rtt_error = ""
        self._next_rtt_retry_at = 0.0
        self._debug = DebugSession()
        self._next_debug_poll_at = 0.0
        self._firmware_busy = False
        self._source_project = default_config()
        self._source_tasks = SourceTasks(lambda payload: self._emit(EventName.SOURCE_TASK, payload), self._download_firmware, self._firmware_built)
        self._firmware_watch_error = None
        self._firmware_watcher = FirmwareWatcher(
            lambda: self._source_project["firmwarePath"], self._refresh_changed_firmware)
        self._firmware_watch_thread = threading.Thread(
            target=self._firmware_watcher.run, args=(self._shutdown,), name="tal-firmware-watch", daemon=True)
        self._sampler.start()
        self._firmware_watch_thread.start()

    def close(self) -> None:
        if self._closed:
            return
        self._closed = True
        self._online_packs.close()
        self._ember_pairing.close()
        self._source_tasks.close()
        self._shutdown.set()
        self._wake.set()
        self._sampler.join(timeout=2.0)
        self._firmware_watch_thread.join(timeout=2.0)
        try:
            with self._connection_lock, self._lock:
                try:
                    errors = self._cleanup_connection_locked(_DisconnectReason.SHUTDOWN)
                    if errors:
                        self._emit(EventName.LOG, {"level": "warning", "message": f"关闭连接时清理异常：{'；'.join(errors)}"})
                    self._pipeline.drain()
                finally:
                    self._recording.close()
        finally:
            try:
                self._pipeline.close()
            finally:
                self._targets.close()

    def handle(self, method: RpcMethod, params: Mapping[str, object]) -> dict[str, object]:
        priority = method in {
            RpcMethod.WRITE_WATCH, RpcMethod.WRITE_WATCHES, RpcMethod.READ_WATCH,
            RpcMethod.SET_SAMPLING_PAUSED, RpcMethod.DEBUG_CONTROL, RpcMethod.RESET_TARGET,
            RpcMethod.DISCONNECT, RpcMethod.TOGGLE_CONNECTION, RpcMethod.SET_WATCHES,
            RpcMethod.SET_CONFIG, RpcMethod.SET_RTT, RpcMethod.CLEAR_SAMPLES,
            RpcMethod.SELECT_TARGET,
            RpcMethod.SET_MONITOR_VISIBILITY,
            RpcMethod.ADD_FREERTOS_WATCH, RpcMethod.GET_FREERTOS_STACK,
        }
        if not priority:
            return self._handle(method, params)
        with self._control_lock:
            self._control_count += 1
            self._controls_idle.clear()
        self._wake.set()
        try:
            return self._handle(method, params)
        finally:
            with self._control_lock:
                self._control_count -= 1
                if not self._control_count:
                    self._controls_idle.set()

    def _handle(self, method: RpcMethod, params: Mapping[str, object]) -> dict[str, object]:
        # Catalog requests run on a worker while connection controls arrive on
        # stdin. Keep reconnect and configuration changes in one transaction.
        if method in {RpcMethod.CONNECT, RpcMethod.DISCONNECT, RpcMethod.TOGGLE_CONNECTION,
                      RpcMethod.SET_CONFIG, RpcMethod.SELECT_TARGET, RpcMethod.RESTORE_PROJECT}:
            with self._connection_lock:
                return self._handle_command(method, params)
        return self._handle_command(method, params)

    def _handle_command(self, method: RpcMethod, params: Mapping[str, object]) -> dict[str, object]:
        if method is RpcMethod.EMBER:
            operation = params.get("operation")
            if operation in {"pair", "forget"} and self._connection_status != "disconnected":
                raise ProtocolError("already_connected", "请先断开目标连接，再管理手机配对。")
            if operation in {"devices", "discover"}:
                return self._ember_pairing.devices(scan=operation == "discover")
            if operation == "status":
                return self._ember_pairing.status()
            if operation == "cancel":
                return self._ember_pairing.cancel()
            if operation == "pair":
                host = _required_string(params, "host").strip()
                port = int(str(params.get("port", "4242")))
                if not host or not 1 <= port <= 65535:
                    raise ProtocolError("invalid_request", "请填写有效的手机地址和端口。")
                import socket
                name = str(params.get("name") or socket.gethostname())
                if not 1 <= len(name.encode()) <= 96 or any(ord(c) < 32 or ord(c) == 127 for c in name):
                    raise ProtocolError("invalid_request", "电脑名称须为 1–96 字节且不含控制字符。")
                return self._ember_pairing.start(host, port, str(params.get("deviceId") or ""), name)
            if operation == "forget":
                result = self._ember_pairing.forget(_required_string(params, "deviceId"))
                if params["deviceId"] == self._remote_config.get("deviceId"):
                    self._remote_config["deviceId"] = ""
                    self._emit(EventName.STATE, {"remoteConfig": dict(self._remote_config)})
                return result
            raise ProtocolError("invalid_request", "未知的 EmberMobile 配对操作。")
        if method is RpcMethod.LIST_TARGETS:
            return {**self._targets.snapshot(), "state": self._targets.selection_state()}
        if method is RpcMethod.ONLINE_TARGET_PACKS:
            return self._online_packs.request(params)
        if method is RpcMethod.INSPECT_TARGET_PACK:
            return self._targets.inspect(_required_string(params, "path"))
        if method is RpcMethod.DISCARD_TARGET_PACK_PREVIEW:
            self._targets.discard_preview(_required_string(params, "previewId"))
            return {}
        if method is RpcMethod.IMPORT_TARGET_PACK:
            result = self._targets.import_pack(_required_string(params, "previewId"))
            return {**result, "state": self._publish_target_state()}
        if method is RpcMethod.REMOVE_TARGET_PACK:
            pack_id = _required_string(params, "packId")
            with self._lock:
                if (self._connection_kind == "local" and self._connection_status != "disconnected"
                        and self._targets.selected.get("packId") == pack_id):
                    raise ProtocolError("pack_in_use", "这个芯片包正在使用，请先断开连接。")
                self._targets.remove(pack_id)
            return {"state": self._publish_target_state()}
        if method is RpcMethod.SELECT_TARGET:
            name = _required_string(params, "name")
            pack_id = params.get("packId", "")
            if not isinstance(pack_id, str):
                raise ProtocolError("invalid_request", "packId must be a string.")
            with self._lock:
                if self._source_tasks.running and self._source_tasks.reserves_probe:
                    raise ProtocolError("source_task_busy", "下载任务执行中，请等待任务完成后更换芯片。")
                previous = self._targets.selected
                self._targets.select(name, pack_id)
                self._target_name = str(self._targets.selected["name"])
                changed = previous != self._targets.selected
                self._publish_target_state()
                if changed:
                    self._reconnect_target_locked()
                return {"state": self._runtime_state_locked()}
        if method is RpcMethod.CANCEL_SOURCE_TASK:
            result = self._source_tasks.cancel()
            self._emit(EventName.SOURCE_TASK, result)
            return {"sourceTask": result}
        if method is RpcMethod.SET_SOURCE_PROJECT:
            return self._set_source_project(params)
        if method is RpcMethod.RESTORE_PROJECT:
            return self._restore_project(params)
        if method is RpcMethod.START_SOURCE_TASK:
            kind = _required_string(params, "kind")
            if self._source_tasks.running:
                raise ProtocolError("source_task_busy", "已有编译或下载任务正在执行。")
            if kind != "build":
                if not capabilities_for_connection(self._connection_kind).firmware_download:
                    raise ProtocolError("download_unsupported", "当前连接不支持固件下载，请使用本地 pyOCD 或 EmberMobile 连接。")
                if self._connection_status != "connected":
                    raise ProtocolError("not_connected", "请先连接调试目标。")
            with self._firmware_lock:
                return {"sourceTask": self._source_tasks.start(kind, dict(self._source_project))}
        if self._source_tasks.running:
            if method is RpcMethod.LOAD_FIRMWARE or (self._source_tasks.reserves_probe and method in {
                RpcMethod.CONNECT, RpcMethod.DISCONNECT, RpcMethod.TOGGLE_CONNECTION, RpcMethod.SET_CONFIG,
            }) or (self._firmware_busy and method in {
                RpcMethod.WRITE_WATCH, RpcMethod.WRITE_WATCHES, RpcMethod.READ_WATCH, RpcMethod.SET_WATCHES, RpcMethod.DEBUG_CONTROL, RpcMethod.SET_BREAKPOINTS,
                RpcMethod.SET_RTT, RpcMethod.SET_SAMPLING_PAUSED, RpcMethod.RESET_TARGET, RpcMethod.CLEAR_SAMPLES,
            }):
                raise ProtocolError("source_task_busy", "编译或下载任务执行中，请等待任务完成。")
        if method is RpcMethod.HANDSHAKE:
            return {
                "protocolVersion": PROTOCOL_VERSION,
                "capabilities": [
                    "symbols",
                    "memorySampling",
                    "watchReadModes",
                    "memoryWrite",
                    "memoryWriteBatch",
                    "rttNormal",
                    "rttPlus",
                    "csvExport",
                    "targetReset",
                    "sourceDebug",
                    "breakpoints",
                    "runControl",
                    "emberMobile",
                    "remoteGdb",
                    "sourceBuild",
                    "firmwareDownload",
                    "targetCatalog",
                    "freeRtos",
                    "rttSessions",
                ],
                "state": self.state_snapshot(),
            }
        if method is RpcMethod.GET_STATE:
            return {"state": self.state_snapshot()}
        if method is RpcMethod.CONFIGURE_FREERTOS:
            return self._configure_freertos(params)
        if method is RpcMethod.ADD_FREERTOS_WATCH:
            return self._add_freertos_watch(params)
        if method is RpcMethod.GET_FREERTOS_STACK:
            return self._freertos_stack(params)
        if method is RpcMethod.CONNECT:
            return self._connect(params)
        if method is RpcMethod.TOGGLE_CONNECTION:
            return self._disconnect() if self._connection_status == "connected" else self._connect(params)
        if method is RpcMethod.DISCONNECT:
            return self._disconnect()
        if method is RpcMethod.LOAD_FIRMWARE:
            return self._load_firmware(params)
        if method is RpcMethod.SET_CONFIG:
            return self._set_config(params)
        if method is RpcMethod.SET_WATCHES:
            return self._set_watches(params)
        if method is RpcMethod.SET_MONITOR_VISIBILITY:
            return self._set_monitor_visibility(params)
        if method is RpcMethod.WRITE_WATCH:
            return self._write_watch(params)
        if method is RpcMethod.WRITE_WATCHES:
            return self._write_watches(params)
        if method is RpcMethod.READ_WATCH:
            return self._read_watch(params)
        if method is RpcMethod.SET_SAMPLING_PAUSED:
            return self._set_sampling_paused(params)
        if method is RpcMethod.SET_RTT:
            return self._set_rtt(params)
        if method is RpcMethod.CLEAR_SAMPLES:
            return self._clear_samples()
        if method is RpcMethod.RESET_TARGET:
            return self._reset_target(params)
        if method is RpcMethod.GET_DEBUG_INFO:
            return self._get_debug_info()
        if method is RpcMethod.SET_BREAKPOINTS:
            return self._set_breakpoints(params)
        if method is RpcMethod.DEBUG_CONTROL:
            return self._debug_control(params)
        if method is RpcMethod.EXPORT_CSV:
            return self._export_csv(params)
        if method is RpcMethod.SHUTDOWN:
            self.close()
            return {"state": self.state_snapshot()}
        raise ProtocolError("unknown_method", f"Unknown backend method: {method}")

    def state_snapshot(self) -> dict[str, object]:
        with self._lock:
            return {
                **self._runtime_state_locked(),
                "freeRtos": self._freertos_snapshot,
                "symbols": [self._symbol_json(symbol) for symbol in self._symbols.values()],
                "watches": [self._watch_json(watch) for watch in self._watches.values()],
                "sourceProject": project_snapshot(self._source_project),
                "sourceTask": self._source_tasks.snapshot(),
                "debug": self._debug.snapshot(include_definitions=True),
            }

    def _runtime_state_locked(self) -> dict[str, object]:
        return {
            **self._targets.selection_state(),
            "connectionStatus": self._connection_status,
            "probeType": self._probe_type,
            "targetName": self._target_name,
            "swdClock": self._swd_clock,
            "serialNumber": self._serial_number,
            "connectionKind": self._connection_kind,
            "remoteConfig": dict(self._remote_config),
            "gatewayProtocolVersion": getattr(getattr(self._memory, "client", None), "protocol_version", None),
            "connectionCapabilities": capabilities_for_connection(self._connection_kind, self._remote_config).to_json(),
            "sampleRateHz": self._sample_rate_hz,
            "memoryOverclock": self._memory_overclock,
            "memoryPipelineDepth": (getattr(self._memory, "memory_pipeline_depth", 0)
                                    if self._connection_status == "connected" else 0),
            "monitorRateHz": self._monitor_rate_hz,
            "rttSampleRateHz": self._rtt_sample_rate_hz,
            "samplingPaused": self._sampling_paused,
            "rttEnabled": self._rtt_enabled,
            "rttProtocol": self._rtt_protocol,
            "rttControlBlockAddress": self._rtt_control_block_address,
            "firmware": dict(self._firmware),
            "elapsedSeconds": self._last_sample_seconds,
            **self._sampling_clock_state(),
            "sampleCount": self._recording.sample_count,
            "rawRecording": self._recording.status(),
            "debug": self._debug.snapshot(),
        }

    def _publish_target_state(self) -> dict[str, object]:
        with self._lock:
            state = self._targets.selection_state()
        self._emit(EventName.STATE, state)
        return state

    def _connect(self, params: Mapping[str, object]) -> dict[str, object]:
        with self._lock:
            if self._closed:
                raise ProtocolError("service_closed", "Backend service is closed.")
            if self._connection_status == "connected":
                return {"state": self._runtime_state_locked()}
            self._apply_config_locked(params)
            self._connection_status = "connecting"
            self._invalidate_freertos_locked()
            self._latest_rtt_values.clear()
            self._monitor_schedule_revision += 1
            for watch in self._watches.values():
                watch.next_monitor_at = 0.0
            connecting_state = self._runtime_state_locked()
        self._emit(EventName.STATE, connecting_state)
        try:
            self._memory = (self._local_memory if self._connection_kind == "local" else
                            self._remote_backend_factory(self._connection_kind, self._remote_config))
            config = PyOcdConnectionConfig(
                target=_target_override(self._target_name),
                frequency_hz=self._swd_frequency_hz,
                unique_id=self._serial_number.strip() or None,
                probe_filter=_probe_filter(self._probe_type),
                pack_path=self._targets.connection_pack() if self._connection_kind == "local" else None,
                part_number=str(self._targets.selected.get("partNumber", "")),
            )
            self._memory.connect(config)
            initial_execution_state = self._memory.debug_state()
            # A successful reconnect restarts the time axis. Keep the previous
            # journal on disk and start a fresh plot/recording epoch together.
            self._clear_samples(preserve_missing=True)
            with self._lock:
                self._debug.execution_state = initial_execution_state
                self._refresh_debug_state_locked(force=True)
        except Exception as error:
            with self._lock:
                cleanup_errors = self._cleanup_connection_locked(_DisconnectReason.CONNECT_FAILED)
                for cleanup_error in cleanup_errors:
                    error.add_note(cleanup_error)
                failed_state = self._runtime_state_locked()
            self._emit(EventName.LOG, {"level": "error", "message": f"连接调试探针失败：{error}"})
            self._emit(EventName.STATE, failed_state)
            if isinstance(error, ProtocolError):
                raise
            raise ProtocolError("connect_failed", "Unable to connect to the debug probe.", str(error)) from error
        with self._lock:
            self._connection_status = "connected"
            self._sampling_paused = True
            self._acquisition_clock.reset()
            self._debug.execution_state = initial_execution_state
            self._debug.apply_breakpoints(self._memory, connected=not self._firmware.get("requiresDownload"))
            if self._firmware.get("requiresDownload"):
                self._debug.execution_state = "unknown"
                self._debug.mark_breakpoints_pending(message="固件已变化，请重新下载后应用断点。")
            state = self._runtime_state_locked()
        label = {"local": "pyOCD 调试探针", "ember": "EmberMobile 私有协议",
                 "emberGdb": "EmberMobile + GDB", "gdb": "远程 GDB"}[self._connection_kind]
        self._emit(EventName.LOG, {"level": "info", "message": f"已连接 {label}。"})
        self._emit(EventName.STATE, state)
        self._wake.set()
        return {"state": state}

    def _disconnect(self) -> dict[str, object]:
        with self._lock:
            cleanup_errors = self._cleanup_connection_locked(_DisconnectReason.USER)
            state = self._runtime_state_locked()
        if cleanup_errors:
            self._emit(EventName.LOG, {"level": "warning", "message": f"断开连接时清理异常：{'；'.join(cleanup_errors)}"})
        self._emit(EventName.LOG, {"level": "info", "message": "已断开调试探针。"})
        self._emit(EventName.STATE, state)
        return {"state": state}

    def _cleanup_connection_locked(self, reason: _DisconnectReason) -> list[str]:
        """Finalize state and attempt every cleanup under the shared probe lock."""
        connected = self._connection_status == "connected"
        lost = reason is _DisconnectReason.LOST
        self._connection_status = "disconnected"
        self._acquisition_clock.reset()
        if lost:
            self._sampling_paused = True
            self._rtt_enabled = False
        elif reason is _DisconnectReason.USER:
            self._sampling_paused = False
        self._debug.execution_state = "unavailable"
        self._debug.stopped_location = None
        self._debug.registers = {}
        self._last_rtt_error = ""
        self._next_rtt_retry_at = 0.0
        self._latest_rtt_values.clear()

        disconnect = self._memory.disconnect
        if lost and self._connection_kind == "local":
            disconnect = getattr(self._memory, "disconnect_lost_probe", disconnect)
        cleanups = [
            ("采样缓冲", lambda: self._flush_pending_samples_locked(wait=not lost)),
            ("内存采集", self._stop_memory_sampling_locked),
            ("RTT Normal", self._normal_rtt.stop),
            ("RTT Plus", self._plus_rtt.stop),
            ("RTT 会话", self._rtt_sessions.close),
        ]
        if connected and reason in {_DisconnectReason.USER, _DisconnectReason.SHUTDOWN}:
            cleanups.append(("断点", lambda: self._debug.remove_breakpoints(self._memory, connected=True)))
        cleanups.append(("目标连接", disconnect))
        errors = []
        for name, cleanup in cleanups:
            try:
                cleanup()
            except Exception as error:
                errors.append(f"{name}：{error}")
        self._debug.mark_breakpoints_pending()
        return errors

    def _get_debug_info(self) -> dict[str, object]:
        with self._lock:
            return {
                "sourceFiles": self._debug.info.source_files,
                "executableLines": self._debug.info.executable_lines,
                "debug": self._debug.snapshot(include_definitions=True),
            }

    def _set_breakpoints(self, params: Mapping[str, object]) -> dict[str, object]:
        replace = "requestedBreakpoints" in params
        if replace:
            requested = _breakpoint_line_map(params["requestedBreakpoints"])
            disabled = _breakpoint_line_map(params.get("disabledBreakpoints", {}))
            paused = params.get("breakpointsPaused", False)
            if not isinstance(paused, bool):
                raise ProtocolError("invalid_request", "breakpointsPaused must be a boolean.")
        else:
            path = _required_string(params, "path")
            requested = _breakpoint_line_map({path: params.get("lines")})
        with self._lock:
            connected = self._connection_status == "connected"
            pending = ("固件已变化，请重新下载后应用断点。"
                       if self._firmware.get("requiresDownload") else None)
            try:
                if replace:
                    self._debug.replace_breakpoints(requested, disabled, paused, self._memory,
                                                    connected=connected, pending_message=pending)
                else:
                    self._debug.set_breakpoints(path, requested[path], self._memory,
                                                connected=connected, pending_message=pending)
            except Exception as error:
                self._emit(EventName.DEBUG, self._debug.snapshot())
                raise ProtocolError("breakpoint_update_failed", "无法更新目标上的断点。", str(error)) from error
            payload = self._debug.snapshot()
            self._emit(EventName.DEBUG, payload)
        return {"debug": payload}

    def _debug_control(self, params: Mapping[str, object]) -> dict[str, object]:
        action = _required_string(params, "action")
        source_step = action in SOURCE_STEP_ACTIONS
        if not source_step and action not in {"halt", "resume", "step"}:
            raise ProtocolError("invalid_request", "Unknown debug action.")
        with self._lock:
            if self._connection_status != "connected":
                raise ProtocolError("not_connected", "Connect a debug probe before controlling the target.")
            if action != "halt":
                self._require_current_firmware_locked()
            try:
                if action == "halt":
                    self._memory.halt()
                elif source_step:
                    if not self._memory.capabilities.target_control:
                        raise RuntimeError("当前连接不支持源码步进。")
                    self._stop_memory_sampling_locked()
                    self._debug.step_source(self._memory, action)
                elif action == "resume":
                    self._debug.continue_or_step(self._memory, resume=True)
                else:
                    self._debug.continue_or_step(self._memory, resume=False)
                self._refresh_debug_state_locked(force=True)
            except Exception as error:
                if source_step and not self._handle_connection_failure_locked(error):
                    # A failed step may already have executed instructions or halted on the way.
                    try:
                        self._refresh_debug_state_locked(force=True)
                    except Exception as refresh_error:
                        self._handle_connection_failure_locked(refresh_error)
                raise ProtocolError("debug_control_failed", "Unable to control the target.", str(error)) from error
            payload = self._debug.snapshot()
        return {"debug": payload}

    def _poll_debug_state_locked(self) -> None:
        try:
            if self._connection_kind == "local":
                check = getattr(self._memory, "check_connection", None)
                if callable(check):
                    check()
            self._refresh_debug_state_locked(force=False)
        except Exception as error:
            if self._handle_connection_failure_locked(error):
                return
            # Sampling and a temporarily inaccessible target should recover on
            # their next poll without turning a transient status read into a
            # transport-level failure.
            return

    def _handle_connection_failure_locked(self, error: Exception) -> bool:
        if self._connection_status != "connected":
            return False
        if self._connection_kind == "local":
            return self._handle_local_probe_failure_locked(error)
        fatal = isinstance(error, (ConnectionError, TimeoutError, OSError)) or (
            isinstance(error, EmberError) and error.code in {"unauthorized", "stale_session", "stale_memory", "not_attached"})
        if not fatal:
            return False
        cleanup_errors = self._cleanup_connection_locked(_DisconnectReason.LOST)
        details = f"；清理异常：{'；'.join(cleanup_errors)}" if cleanup_errors else ""
        self._emit(EventName.LOG, {"level": "error", "message": f"远程连接已中断：{error}{details}"})
        self._emit(EventName.STATE, self._runtime_state_locked())
        return True

    def _handle_local_probe_failure_locked(self, error: Exception) -> bool:
        from pyocd.core.exceptions import ProbeDisconnected

        check = getattr(self._memory, "check_connection", None)
        if not callable(check):
            return False
        try:
            check(error=error, force=True)
        except ProbeDisconnected as disconnected:
            reason = str(disconnected)
        except Exception:
            # Presence checks are advisory unless they confirm transport loss.
            # A failed check must not escape the sampler's error handler.
            return False
        else:
            recover = getattr(self._memory, "recover_swd_transfer", None)
            if callable(recover) and recover(error):
                self._emit(EventName.LOG, {"level": "info", "message": "SWD 调试链路已重新同步。"})
            return False

        cleanup_errors = self._cleanup_connection_locked(_DisconnectReason.LOST)
        message = "本地调试探针连接已中断，已停止采样；请重新连接探针。"
        self._emit(EventName.STATE, self._runtime_state_locked())
        # ERROR already creates the frontend log entry and connection feedback.
        self._emit(EventName.ERROR, {"code": "probe_disconnected", "message": message,
                   "details": "；".join([reason, *cleanup_errors])})
        return True

    def _refresh_debug_state_locked(self, *, force: bool) -> None:
        if self._firmware.get("requiresDownload"):
            return
        if not self._debug.refresh(self._memory, force=force):
            return
        if self._reconcile_acquisition_clock_locked():
            self._emit(EventName.STATE, self._sampling_clock_state())
        if self._debug.execution_state == "halted" and not self._memory.capabilities.memory_sampling:
            symbols = [watch.symbol for watch in self._watches.values()
                       if not watch.symbol.missing and not watch.symbol.is_rtt and watch.mode != "manual"
                       and (watch.mode != "monitor" or watch.monitor_enabled)]
            if symbols:
                self._publish_watch_values_locked(self._memory.read_symbols(symbols))
        self._emit(EventName.DEBUG, self._debug.snapshot())

    def _set_config(self, params: Mapping[str, object]) -> dict[str, object]:
        with self._lock:
            previous = self._targets.selected
            self._apply_config_locked(params)
            if previous != self._targets.selected:
                self._publish_target_state()
                self._reconnect_target_locked()
            state = self._runtime_state_locked()
        self._emit(EventName.STATE, state)
        self._wake.set()
        return {"state": state}

    def _restore_project(self, params: Mapping[str, object]) -> dict[str, object]:
        source = params.get("sourceProject")
        connection = params.get("connection", {})
        if not isinstance(source, dict) or not isinstance(connection, dict):
            raise ProtocolError("invalid_request", "Invalid project settings.")
        protocol = params.get("rttProtocol")
        enabled, paused = params.get("rttEnabled"), params.get("samplingPaused")
        if protocol not in ("normal", "plus") or not isinstance(enabled, bool) or not isinstance(paused, bool):
            raise ProtocolError("invalid_request", "Invalid project acquisition settings.")
        requested = _breakpoint_line_map(params.get("requestedBreakpoints", {}))
        disabled = _breakpoint_line_map(params.get("disabledBreakpoints", {}))
        with self._firmware_lock:
            if self._source_tasks.running:
                raise ProtocolError("source_task_busy", "任务执行期间不能打开项目。")
            config = normalize_config(default_config(), source)
            path = Path(str(config["firmwarePath"])) if config["firmwarePath"] else None
            image = self._parse_firmware(path, params.get("loadId")) if path is not None and path.is_file() else None
            symbols = {symbol.key: symbol for symbol in image.symbols} if image else {}
            watches, _ = self._prepare_watches(params.get("watches"), symbols, {})
            with self._lock:
                if self._connection_status != "disconnected":
                    connection = {key: connection[key] for key in ("sampleRateHz", "monitorRateHz", "rttSampleRateHz")
                                  if key in connection}
                requested_kind = connection.get("connectionKind", self._connection_kind)
                if enabled and requested_kind == "gdb":
                    raise ProtocolError("unsupported_operation", "独立 GDB 连接不提供 RTT。")
                self._apply_config_locked(connection)
                previous_fingerprint = self._firmware["fingerprint"]
                needs_download = bool(image and (
                    (self._firmware.get("requiresDownload") and path == Path(self._source_project["firmwarePath"]))
                    or (self._connection_status == "connected" and previous_fingerprint
                        and image.fingerprint != previous_fingerprint)
                ))
                if not needs_download:
                    self._stop_rtt_locked()
                self._commit_firmware(config, image, requires_download=needs_download, project_watches=watches,
                                      breakpoint_settings=(requested, disabled, False))
                self._monitor_schedule_revision += 1
                self._rtt_enabled, self._rtt_protocol = enabled and not needs_download, protocol
                self._sampling_paused = paused or needs_download
                self._rotate_capture_locked()
                state = self.state_snapshot()
                self._emit(EventName.PROJECT_RESTORED, state)
        self._wake.set()
        return {"firmwareRevision": state["firmware"]["revision"]}

    def _reconnect_target_locked(self) -> None:
        if self._connection_status != "connected":
            return
        paused = self._sampling_paused
        self._disconnect()
        try:
            self._connect({})
        finally:
            self._sampling_paused = paused
            self._reconcile_acquisition_clock_locked()
            self._emit(EventName.STATE, self._runtime_state_locked())

    def _prepare_watches(self, raw_watches, symbols, previous):
        if not isinstance(raw_watches, list):
            raise ProtocolError("invalid_request", "watches must be an array.")
        new_watches: dict[str, WatchedVariable] = {}
        restored_missing: dict[str, SymbolInfo] = {}
        for raw in raw_watches:
            if not isinstance(raw, Mapping):
                raise ProtocolError("invalid_request", "Each watch must be an object.")
            key = _required_string(raw, "key")
            if key in new_watches:
                raise ProtocolError("invalid_request", "Duplicate watch key.", key)
            symbol = symbols.get(key)
            saved = raw.get("symbol")
            if symbol is None and isinstance(saved, Mapping) and saved.get("missing") is True:
                address, size = saved.get("address"), saved.get("size")
                if not isinstance(address, int) or address < 0 or not isinstance(size, int) or size < 0:
                    raise ProtocolError("invalid_request", "Invalid historical symbol metadata.")
                symbol = SymbolInfo(_required_string(saved, "name"), address, size,
                    _required_string(saved, "type"), _required_string(saved, "section"),
                    _required_string(saved, "source"), encoding=_optional_string(saved, "encoding") or "",
                    diagnostic="新固件中不存在或无法唯一匹配", missing=True)
                if symbol.key != key:
                    raise ProtocolError("invalid_request", "Historical symbol key does not match metadata.")
                restored_missing[key] = symbol
            if symbol is None:
                raise ProtocolError("unknown_symbol", "Watch references an unknown symbol.", key)
            old = previous.get(key)
            read_mode = raw.get("readMode")
            if read_mode is None:
                read_mode = ("capture" if raw["sampling"] else "monitor") if "sampling" in raw else (old.mode if old else "capture")
            if not isinstance(read_mode, str) or read_mode not in {"capture", "monitor", "manual"}:
                raise ProtocolError("invalid_request", "readMode must be capture, monitor or manual.")
            monitor_rate = raw.get("monitorRateHz", old.monitor_rate_hz if old else None)
            monitor_enabled = raw.get("monitorEnabled", True)
            if not isinstance(monitor_enabled, bool):
                raise ProtocolError("invalid_request", "monitorEnabled must be a boolean.")
            if monitor_rate is not None:
                monitor_rate = _monitor_frequency(monitor_rate)
            new_watches[key] = WatchedVariable(
                symbol=symbol,
                color=_optional_string(raw, "color") or (old.color if old else "#5EEAD4"),
                plot_enabled=read_mode == "capture" and bool(raw.get("plotted", old.plot_enabled if old else False)),
                sampling_enabled=read_mode == "capture",
                value=old.value if old else "",
                read_mode=str(read_mode),
                monitor_rate_hz=monitor_rate,
                monitor_enabled=monitor_enabled,
                updated_at_ms=old.updated_at_ms if old else None,
                next_monitor_at=(old.next_monitor_at if old and old.mode == read_mode
                                 and (old.monitor_enabled or not monitor_enabled)
                                 and old.monitor_rate_hz == monitor_rate else 0.0),
            )
        return new_watches, restored_missing

    def _set_watches(self, params: Mapping[str, object]) -> dict[str, object]:
        with self._lock:
            new_watches, restored_missing = self._prepare_watches(
                params.get("watches"), self._symbols, self._watches)
            # Seal the old acquisition policy without waiting for disk I/O.
            self._flush_pending_samples_locked(wait=False)
            membership_changed = set(new_watches) != set(self._watches)
            self._watches = new_watches
            self._symbols.update(restored_missing)
            self._latest_rtt_values = {key: value for key, value in self._latest_rtt_values.items() if key in new_watches}
            self._monitor_schedule_revision += 1
            if (self._connection_status == "connected" and self._debug.execution_state == "halted"
                    and not self._memory.capabilities.memory_sampling):
                self._refresh_debug_state_locked(force=True)
            if self._rtt_protocol == "plus" and membership_changed:
                self._stop_rtt_locked()
            state = {"watches": [self._watch_json(watch) for watch in self._watches.values()]}
            if restored_missing:
                state["symbols"] = [self._symbol_json(symbol) for symbol in self._symbols.values()]
        self._emit(EventName.STATE, state)
        self._wake.set()
        return {"state": state}

    def _set_monitor_visibility(self, params: Mapping[str, object]) -> dict[str, object]:
        keys = params.get("enabledKeys")
        if not isinstance(keys, list) or any(not isinstance(key, str) or not key for key in keys):
            raise ProtocolError("invalid_request", "enabledKeys must be an array of symbol keys.")
        enabled = set(keys)
        with self._lock:
            changed = False
            for key, watch in self._watches.items():
                # RTT producers keep their existing lifecycle and presentation rate.
                if watch.mode != "monitor":
                    continue
                active = (watch.symbol.is_rtt or (self._rtt_enabled and self._rtt_protocol == "plus")
                          or key in enabled)
                if watch.monitor_enabled == active:
                    continue
                watch.monitor_enabled = active
                if active:
                    watch.next_monitor_at = 0.0
                changed = True
            if changed:
                self._monitor_schedule_revision += 1
        if changed:
            self._wake.set()
        # Visibility never replaces watches, flushes capture, or rebuilds streams.
        return {}

    def _write_watch(self, params: Mapping[str, object]) -> dict[str, object]:
        key = _required_string(params, "key")
        value_text = _required_string(params, "value")
        with self._lock:
            self._require_current_firmware_locked()
            watch = self._watches.get(key)
            if watch is None:
                raise ProtocolError("unknown_watch", "Watch does not exist.", key)
            if not watch.symbol.is_writable:
                raise ProtocolError("readonly_symbol", "This symbol is read-only.", watch.symbol.name)
            if not self._memory.capabilities.memory_write:
                raise ProtocolError("unsupported_operation", "EmberMobile 私有协议不支持内存写入，请使用 GDB。")
            if self._connection_status != "connected":
                raise ProtocolError("not_connected", "Connect a debug probe before writing variables.")
            try:
                watch.value = self._memory.write_symbol(watch.symbol, value_text)
                watch.updated_at_ms = time.time_ns() // 1_000_000
            except Exception as error:
                if self._connection_kind == "local":
                    self._handle_local_probe_failure_locked(error)
                raise ProtocolError("write_failed", "Unable to write and verify the variable.", str(error)) from error
            state = {"watches": [self._watch_json(item) for item in self._watches.values()]}
        self._emit(EventName.LOG, {"level": "info", "message": f"已写入 {watch.symbol.name} 并完成回读验证。"})
        self._emit(EventName.STATE, state)
        return {"state": state}

    def _write_watches(self, params: Mapping[str, object]) -> dict[str, object]:
        raw = params.get("writes")
        if not isinstance(raw, list) or not 1 <= len(raw) <= 64:
            raise ProtocolError("invalid_request", "writes must contain 1..64 entries.")
        with self._lock:
            self._require_current_firmware_locked()
            if self._connection_status != "connected":
                raise ProtocolError("not_connected", "Connect a debug probe before writing variables.")
            if not self._memory.capabilities.memory_write:
                raise ProtocolError("unsupported_operation", "当前连接不支持内存写入。")
            watches, writes, keys = [], [], set()
            for entry in raw:
                if not isinstance(entry, Mapping):
                    raise ProtocolError("invalid_request", "Each write must be an object.")
                key, value = _required_string(entry, "key"), _required_string(entry, "value")
                if key in keys:
                    raise ProtocolError("invalid_request", "Batch writes cannot repeat a variable.")
                keys.add(key)
                watch = self._watches.get(key)
                if watch is None:
                    raise ProtocolError("unknown_watch", "Watch does not exist.", key)
                if not watch.symbol.is_writable:
                    raise ProtocolError("readonly_symbol", "This symbol is read-only.", watch.symbol.name)
                watches.append(watch)
                writes.append((watch.symbol, value))
            try:
                values = self._memory.write_symbols(writes)
                if set(values) != keys:
                    raise RuntimeError("批量回读未返回全部变量。")
                stamp = time.time_ns() // 1_000_000
                self._remember_values_locked(values, updated_at_ms=stamp)
                payload = {"values": [self._watch_value_json(watch) for watch in watches]}
            except Exception as error:
                # No retry: a failed batch can have already changed the target.
                if self._connection_kind == "local":
                    self._handle_local_probe_failure_locked(error)
                raise ProtocolError("write_failed", "Unable to write and verify the variables.", str(error)) from error
        self._emit(EventName.WATCH_VALUES, payload)
        self._emit(EventName.LOG, {"level": "info", "message": f"已写入 {len(watches)} 个变量并完成回读验证。"})
        return payload

    def _read_watch(self, params: Mapping[str, object]) -> dict[str, object]:
        key = _required_string(params, "key")
        with self._lock:
            self._require_current_firmware_locked()
            watch = self._watches.get(key)
            if watch is None:
                raise ProtocolError("unknown_watch", "Watch does not exist.", key)
            if watch.symbol.missing:
                raise ProtocolError("symbol_missing", "新固件中不存在此变量，已停止读取。", watch.symbol.name)
            if self._connection_status != "connected":
                raise ProtocolError("not_connected", "请先连接调试探针。")
            can_read_memory = (self._memory.capabilities.memory_sampling
                               or self._debug.execution_state == "halted")
            if watch.symbol.is_rtt or (not can_read_memory and self._rtt_enabled and self._rtt_protocol == "plus"):
                latest = self._latest_rtt_values.get(key)
                if latest is None:
                    raise ProtocolError("no_data", "尚未收到此 RTT 变量的数据。")
                self._publish_watch_values_locked({key: latest[0]}, updated_at_ms=latest[1])
            else:
                if not can_read_memory:
                    raise ProtocolError("target_running", "当前 GDB 连接需要暂停目标后读取内存。")
                try:
                    self._publish_watch_values_locked(self._memory.read_symbols([watch.symbol]))
                except Exception as error:
                    self._handle_connection_failure_locked(error)
                    raise ProtocolError("read_failed", "变量读取失败。", str(error)) from error
            return {"values": [self._watch_value_json(watch)]}

    def _set_sampling_paused(self, params: Mapping[str, object]) -> dict[str, object]:
        paused = params.get("paused")
        if not isinstance(paused, bool):
            raise ProtocolError("invalid_request", "paused must be a boolean.")
        with self._lock:
            if not paused:
                self._require_current_firmware_locked()
            if not paused and self._recording.failure is not None:
                self._emit(EventName.STATE, {"samplingPaused": True})
                raise ProtocolError("raw_recording_failed", "请解决记录写入错误后清空采样，开启新记录。")
            self._sampling_paused = paused
            self._reconcile_acquisition_clock_locked()
            if paused:
                self._stop_memory_sampling_locked()
            state = {
                "samplingPaused": self._sampling_paused,
                "elapsedSeconds": self._last_sample_seconds,
                **self._sampling_clock_state(),
            }
        self._emit(EventName.LOG, {"level": "info", "message": "采集已暂停，低频监视继续。" if paused else "采集已继续。"})
        self._emit(EventName.STATE, state)
        self._wake.set()
        return {"state": state}

    def _set_rtt(self, params: Mapping[str, object]) -> dict[str, object]:
        enabled = params.get("enabled")
        if not isinstance(enabled, bool):
            raise ProtocolError("invalid_request", "enabled must be a boolean.")
        with self._lock:
            protocol = params.get("protocol", self._rtt_protocol)
            if protocol not in ("normal", "plus"):
                raise ProtocolError("invalid_request", "RTT protocol must be normal or plus.")
            if enabled:
                self._require_current_firmware_locked()
            if enabled and self._connection_kind == "gdb":
                raise ProtocolError("unsupported_operation", "独立 GDB 连接不提供 RTT，请使用 EmberMobile + GDB。")
            rate = _positive_number(params["rateHz"], "rateHz") if "rateHz" in params else None
            address = (_optional_address(params["controlBlockAddress"])
                       if "controlBlockAddress" in params else self._rtt_control_block_address)

            self._rtt_enabled = enabled
            self._rtt_protocol = str(protocol)
            self._rtt_control_block_address = address
            if rate is not None:
                self._rtt_sample_rate_hz = rate
                self._configure_rtt_timebases_locked()
            self._stop_rtt_locked()
            state = self._runtime_state_locked()
        self._emit(EventName.STATE, state)
        self._wake.set()
        return {"state": state}

    def _clear_samples(self, *, preserve_missing=False) -> dict[str, object]:
        with self._lock:
            self._stop_memory_sampling_locked()
            self._flush_pending_samples_locked()
            self._rotate_capture_locked()
            state = {"elapsedSeconds": 0.0, "sampleCount": 0, "rawRecording": self._recording.status(),
                     "samplingPaused": self._sampling_paused,
                     **self._sampling_clock_state()}
        self._emit(EventName.SAMPLES_CLEARED, {"preserveMissing": True} if preserve_missing else {})
        self._emit(EventName.STATE, state)
        return {"state": state}

    def _rotate_capture_locked(self) -> None:
        try:
            self._pipeline.rotate()
        except OSError as error:
            self._sampling_paused = True
            self._emit(EventName.ERROR, {"code": "recording_close_failed",
                       "message": "旧采样记录关闭失败，已创建新会话并暂停采样。", "details": str(error)})
        self._last_sample_seconds = 0.0
        self._reset_capture_timing_locked()
        self._acquisition_clock.reset(running=self._acquisition_should_run())

    def _reset_target(self, params: Mapping[str, object]) -> dict[str, object]:
        halt = params.get("halt", False)
        if not isinstance(halt, bool):
            raise ProtocolError("invalid_request", "halt must be a boolean.")
        with self._lock:
            if self._connection_status != "connected":
                raise ProtocolError("not_connected", "Connect a debug probe before resetting the target.")
            try:
                self._stop_rtt_locked()
                self._memory.reset(halt=halt)
                self._rtt_sessions.close()
                self._invalidate_freertos_locked()
                self._refresh_debug_state_locked(force=True)
            except Exception as error:
                raise ProtocolError("reset_failed", "Unable to reset target.", str(error)) from error
        self._emit(EventName.LOG, {"level": "info", "message": "目标已复位并暂停。" if halt else "目标已复位并运行。"})
        with self._lock:
            return {"state": self._runtime_state_locked()}

    def prepare_csv_export(self, params: Mapping[str, object]):
        path = Path(_required_string(params, "path")).expanduser()
        if path.suffix.lower() != ".csv":
            path = path.with_suffix(".csv")
        with self._lock:
            self._flush_pending_samples_locked(wait=False, block=True)
            # This ordered fence captures the click's committed prefix. Later
            # batches, clear, or reconnect cannot move the export boundary.
            snapshot = self._pipeline.snapshot()
        return path, snapshot

    def finish_csv_export(self, prepared) -> dict[str, object]:
        path, snapshot = prepared
        try:
            source, boundary, expected_count = snapshot.result()
        except ValueError as error:
            raise ProtocolError("no_samples", "There are no samples to export.") from error
        count = export_recording_csv(source, path, boundary)
        if count != expected_count:
            raise ProtocolError("recording_incomplete", "Raw recording row count mismatch.")
        self._emit(EventName.LOG, {"level": "info", "message": f"已导出 {count} 帧完整原始采样 CSV：{path}"})
        return {"path": str(path), "sampleCount": count}

    def _export_csv(self, params: Mapping[str, object]) -> dict[str, object]:
        return self.finish_csv_export(self.prepare_csv_export(params))

    def _apply_config_locked(self, params: Mapping[str, object]) -> None:
        kind = params.get("connectionKind", self._connection_kind)
        if not isinstance(kind, str) or kind not in CONNECTION_KINDS:
            raise ProtocolError("invalid_request", "Unknown connectionKind.")
        remote = params.get("remoteConfig", {})
        if not isinstance(remote, Mapping) or any(key not in REMOTE_DEFAULTS for key in remote):
            raise ProtocolError("invalid_request", "Invalid remoteConfig fields.")
        if any(not isinstance(value, str) for value in remote.values()):
            raise ProtocolError("invalid_request", "remoteConfig values must be strings.")
        merged = {**self._remote_config, **remote}
        if self._connection_status != "disconnected" and (kind != self._connection_kind or merged != self._remote_config):
            raise ProtocolError("already_connected", "请先断开连接，再修改远程连接设置。")

        probe_type = _required_string(params, "probeType") if "probeType" in params else self._probe_type
        name = _required_string(params, "targetName") if "targetName" in params else self._target_name
        swd_clock, swd_frequency_hz = self._swd_clock, self._swd_frequency_hz
        if "swdClock" in params:
            swd_clock = _required_string(params, "swdClock")
            swd_frequency_hz = _parse_frequency_hz(swd_clock)
        serial = _required_string(params, "serialNumber") if "serialNumber" in params else self._serial_number
        sample_rate = (_positive_number(params["sampleRateHz"], "sampleRateHz")
                       if "sampleRateHz" in params else self._sample_rate_hz)
        memory_overclock = params.get("memoryOverclock", self._memory_overclock)
        if not isinstance(memory_overclock, bool):
            raise ProtocolError("invalid_request", "memoryOverclock must be a boolean.")
        monitor_rate = _monitor_frequency(params["monitorRateHz"]) if "monitorRateHz" in params else None
        rtt_rate = (_positive_number(params["rttSampleRateHz"], "rttSampleRateHz")
                    if "rttSampleRateHz" in params else None)

        pack_id = params.get("targetPackId")
        if "targetPackId" in params and not isinstance(pack_id, str):
            raise ProtocolError("invalid_request", "targetPackId must be a string.")
        if name != self._target_name or (pack_id is not None and pack_id != self._targets.selected.get("packId", "")):
            self._targets.select(name, pack_id or "", legacy=pack_id is None)
            name = str(self._targets.selected["name"])
        self._connection_kind = kind
        self._remote_config = merged
        if kind == "gdb":
            self._rtt_enabled = False
        self._probe_type = probe_type
        self._target_name = name
        self._swd_clock, self._swd_frequency_hz = swd_clock, swd_frequency_hz
        self._serial_number = serial
        self._sample_rate_hz = sample_rate
        self._memory_overclock = memory_overclock
        if monitor_rate is not None:
            self._monitor_rate_hz = monitor_rate
            self._monitor_schedule_revision += 1
            for watch in self._watches.values():
                if watch.monitor_rate_hz is None:
                    watch.next_monitor_at = 0.0
        if rtt_rate is not None:
            self._rtt_sample_rate_hz = rtt_rate
            self._configure_rtt_timebases_locked()

    @staticmethod
    def _symbol_json(symbol: SymbolInfo) -> dict[str, object]:
        return {
            "key": symbol.key,
            "source": symbol.source_file,
            "name": symbol.name,
            "address": symbol.address,
            "type": symbol.kind,
            "size": symbol.size,
            "section": symbol.section,
            "writable": symbol.is_writable,
            "dataSource": symbol.data_source,
            **({"encoding": symbol.encoding} if symbol.encoding else {}),
            **({"diagnostic": symbol.diagnostic} if symbol.diagnostic else {}),
            **({"missing": True} if symbol.missing else {}),
        }

    @staticmethod
    def _watch_json(watch: WatchedVariable) -> dict[str, object]:
        return {
            "key": watch.symbol.key,
            "color": watch.color,
            "plotted": watch.plot_enabled,
            "sampling": watch.sampling_enabled,
            "readMode": watch.mode,
            "monitorRateHz": watch.monitor_rate_hz,
            "updatedAtMs": watch.updated_at_ms,
            "value": json_value(watch.value),
        }

    def _emit(self, name: EventName, params: object) -> None:
        if not self._closed:
            self._emit_event(name, params)


def _breakpoint_line_map(value: object) -> dict[str, set[int]]:
    if not isinstance(value, dict) or any(
        not isinstance(path, str) or not path.strip() or not isinstance(lines, list)
        or any(type(line) is not int or line <= 0 for line in lines)
        for path, lines in value.items()
    ):
        raise ProtocolError("invalid_request", "Breakpoints must map source paths to positive line numbers.")
    return {path: set(lines) for path, lines in value.items()}


def _required_string(values: Mapping[str, object], name: str) -> str:
    value = values.get(name)
    if not isinstance(value, str):
        raise ProtocolError("invalid_request", f"{name} must be a string.")
    return value


def _optional_string(values: Mapping[str, object], name: str) -> str | None:
    value = values.get(name)
    return value if isinstance(value, str) else None


def _monitor_frequency(value: object) -> float:
    number = _positive_number(value, "monitorRateHz")
    if not 0.5 <= number <= 10:
        raise ProtocolError("invalid_request", "监视频率必须在 0.5–10 Hz 之间。")
    return number


def _positive_number(value: object, name: str) -> float:
    if isinstance(value, bool):
        raise ProtocolError("invalid_request", f"{name} must be a number.")
    try:
        number = float(value)
    except (TypeError, ValueError) as error:
        raise ProtocolError("invalid_request", f"{name} must be a number.") from error
    if not math.isfinite(number) or number <= 0:
        raise ProtocolError("invalid_request", f"{name} must be a positive finite number.")
    return number


def _optional_address(value: object) -> int | None:
    if value is None or value == "":
        return None
    if isinstance(value, int) and not isinstance(value, bool):
        return value
    if isinstance(value, str):
        try:
            return int(value, 0)
        except ValueError as error:
            raise ProtocolError("invalid_request", "controlBlockAddress must be a valid integer address.") from error
    raise ProtocolError("invalid_request", "controlBlockAddress must be an integer address.")


def _target_override(target_name: str) -> str | None:
    normalized = target_name.strip()
    return None if not normalized or normalized.casefold() == "auto" else normalized


def _probe_filter(probe_type: str) -> str | None:
    value = probe_type.strip().casefold()
    if not value or "自动" in probe_type or "auto" in value:
        return None
    if "cmsis" in value or "dap" in value:
        return "cmsis-dap"
    if "st-link" in value or "stlink" in value:
        return "st-link"
    if "j-link" in value or "jlink" in value:
        return "j-link"
    return probe_type.strip()


def _parse_frequency_hz(text: str) -> int:
    normalized = text.strip().lower().replace(" ", "")
    factors = {"mhz": 1_000_000, "khz": 1_000, "hz": 1}
    for suffix, factor in factors.items():
        if normalized.endswith(suffix):
            normalized = normalized[: -len(suffix)]
            try:
                value = float(normalized) * factor
            except ValueError as error:
                raise ProtocolError("invalid_request", "swdClock must be a valid frequency.") from error
            if not math.isfinite(value) or not 1_000 <= value <= 100_000_000:
                raise ProtocolError("invalid_request", "swdClock must be between 1 kHz and 100 MHz.")
            return int(round(value))
    raise ProtocolError("invalid_request", "swdClock must include Hz, kHz, or MHz.")
