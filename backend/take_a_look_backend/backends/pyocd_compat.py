"""Private driver access and session-local workarounds for pyOCD 0.47."""
from __future__ import annotations

import io
from collections.abc import Iterator
from contextlib import contextmanager
from dataclasses import dataclass
from functools import wraps
from typing import Any


@dataclass(frozen=True)
class UsbDeviceLocation:
    bus: int
    address: int
    vendor_id: int
    product_id: int
    backend: Any


def probe_usb_device(probe: Any) -> Any | None:
    from pyocd.probe.cmsis_dap_probe import CMSISDAPProbe
    from pyocd.probe.stlink_probe import StlinkProbe

    link = getattr(probe, "_link", None)
    if isinstance(probe, StlinkProbe):
        return getattr(getattr(link, "_device", None), "_dev", None)
    if isinstance(probe, CMSISDAPProbe):
        return getattr(getattr(link, "_interface", None), "dev", None)
    return None


def usb_device_location(device: Any) -> UsbDeviceLocation | None:
    bus, address = getattr(device, "bus", None), getattr(device, "address", None)
    backend = getattr(getattr(device, "_ctx", None), "backend", None)
    if bus is None or address is None or backend is None:
        return None
    return UsbDeviceLocation(bus, address, device.idVendor, device.idProduct, backend)


def jlink_probe_connected(probe: Any) -> bool | None:
    connected = getattr(getattr(probe, "_link", None), "connected", None)
    return bool(connected()) if callable(connected) else None


@contextmanager
def guard_cmsis_dap_open(probe: Any) -> Iterator[None]:
    """Bound USB waits during discovery without changing normal transfer timeouts."""
    from pyocd.core.exceptions import Error, ProbeError
    from pyocd.probe.cmsis_dap_probe import CMSISDAPProbe
    from pyocd.probe.pydapaccess.interface.interface import Interface

    link = getattr(probe, "_link", None)
    interface = getattr(link, "_interface", None)
    if not isinstance(probe, CMSISDAPProbe) or not isinstance(interface, Interface):
        yield
        return

    original_open = link.open
    seconds, millis = interface.DEFAULT_USB_TIMEOUT_S, interface.DEFAULT_USB_TIMEOUT_MS
    hint = "使用无线 DAPLink 时，请确认主机已连上从机后重试。"

    @wraps(original_open)
    def open_link() -> None:
        try:
            original_open()
        except Exception as error:
            # pyOCD 0.47 opens USB before reading DAP_Info. Until those reads
            # succeed link.close() is a no-op, and the temporary board lookup
            # suppresses DAP errors and retries on the still-claimed interface.
            if not link.is_open and getattr(interface, "closed", None) is False:
                try:
                    interface.close()
                except Exception as cleanup_error:
                    error.add_note(f"USB 接口清理异常：{cleanup_error}")
            raise RuntimeError(f"CMSIS-DAP 初始化失败。{hint}（{error}）") from error

    link.open = open_link
    interface.DEFAULT_USB_TIMEOUT_S = min(seconds, 3)
    interface.DEFAULT_USB_TIMEOUT_MS = min(millis, 1000 * interface.DEFAULT_USB_TIMEOUT_S)
    try:
        yield
    except Error as error:
        # DebugPort replaces DAP_Connect errors with "Target not detected".
        cause = error.__cause__
        if isinstance(cause, ProbeError):
            raise RuntimeError(f"无法连接目标。{hint}（{cause}）") from error
        raise
    finally:
        link.open = original_open
        interface.DEFAULT_USB_TIMEOUT_S = seconds
        interface.DEFAULT_USB_TIMEOUT_MS = millis


def fix_jlink_open_order(probe: Any, session: Any) -> None:
    """pyOCD 0.47 compares SDK versions to "9.14" as text, misordering 10.x."""
    from pylink import JLink
    from pyocd.probe.jlink_probe import JLinkProbe

    if not isinstance(probe, JLinkProbe):
        return
    link = getattr(probe, "_link", None)
    if not isinstance(link, JLink) or int(link.version.split(".", 1)[0]) < 10:
        return
    if not session.options.get("jlink.non_interactive"):
        return

    # Suppress dialogs only after open succeeds. PyLink 2.1.2 handles SDK checks.
    session.options["jlink.non_interactive"] = False
    original_open = link.open

    @wraps(original_open)
    def open_non_interactive(*args: Any, **kwargs: Any) -> None:
        original_open(*args, **kwargs)
        link.disable_dialog_boxes()

    link.open = open_non_interactive


def close_pyocd_session(session: Any, *, probe_lost: bool) -> None:
    if probe_lost:
        # Session.close() uninits the board and can resume the target. Mark the
        # session closed before releasing the host handle so it cannot do so later.
        session._closed = True
        session.probe.close()
    else:
        try:
            session.close()
        except Exception as error:
            # An unexpected board-uninit failure must still release the host
            # handle. Preserve that original error if the fallback also fails.
            try:
                session._closed = True
                session.probe.close()
            except Exception as cleanup_error:
                error.add_note(f"探针句柄清理异常：{cleanup_error}")
            raise


def normalise_pack_svd(target: Any) -> None:
    """Repair whitespace before a pack SVD's XML declaration in memory only."""
    location = getattr(target, "_svd_location", None)
    if location is None or not isinstance(location.filename, io.BytesIO):
        return
    data = location.filename.getvalue()
    bom = b"\xef\xbb\xbf" if data.startswith(b"\xef\xbb\xbf") else b""
    stripped = data[len(bom):].lstrip(b" \t\r\n")
    if stripped.startswith(b"<?xml") and bom + stripped != data:
        location.filename = io.BytesIO(bom + stripped)


def guard_dap_error_recovery(target: Any) -> None:
    """Keep pyOCD error paths bounded and their SELECT locks balanced."""
    from pyocd.core.exceptions import Error
    from pyocd.coresight.dap import DebugPort

    dp = getattr(target, "dp", None)
    if not isinstance(dp, DebugPort) or getattr(dp, "_tal_recovery_guarded", False):
        return

    _guard_dp_select_locking(dp)
    original = dp._handle_error
    recovering = False

    @wraps(original)
    def handle_error(error: Exception, num: int) -> None:
        nonlocal recovering
        if recovering:
            return
        recovering = True
        try:
            original(error, num)
        except Error as recovery_error:
            # pyOCD's callers release their probe locks and re-raise the original
            # transfer error AFTER _handle_error returns. Preserve that path,
            # including the MEM-AP's fault address annotation.
            error.add_note(f"调试链路错误恢复失败：{recovery_error}")
        finally:
            recovering = False

    dp._handle_error = handle_error
    dp._tal_recovery_guarded = True


def recover_swd_link(target: Any) -> bool:
    """Re-synchronise a failed SW-DP without reopening the target session."""
    from pylink.errors import JLinkException
    from pyocd.core.exceptions import ProbeError, TransferError
    from pyocd.coresight.ap import MEM_AP
    from pyocd.coresight.dap import (
        ADIVersion, CDBGPWRUPACK, CDBGPWRUPREQ, CSYSPWRUPACK, CSYSPWRUPREQ,
        DP_CTRL_STAT, DP_IDR, MASKLANE, TRNNORMAL, DebugPort,
    )
    from pyocd.probe.cmsis_dap_probe import CMSISDAPProbe
    from pyocd.probe.debug_probe import DebugProbe
    from pyocd.probe.jlink_probe import JLinkProbe
    from pyocd.utility.timeout import Timeout

    dp = getattr(target, "dp", None)
    if not isinstance(dp, DebugPort) or not dp.dpidr.idr or dp.adi_version != ADIVersion.ADIv5:
        return False
    probe = dp.probe
    if not isinstance(probe, (CMSISDAPProbe, JLinkProbe)) or probe.wire_protocol != DebugProbe.Protocol.SWD:
        return False
    if isinstance(probe, JLinkProbe) and probe._link.target_connected():
        return False  # Native J-Link sessions manage their own target state.

    power_ack = CDBGPWRUPACK | CSYSPWRUPACK
    dp.lock()
    try:
        try:
            # A CMSIS-DAP ABORT can be deferred. Only a completed readback
            # tells us that the DP is accessible after clearing a fault.
            probe.flush()
            dp.clear_sticky_err()
            if dp.read_reg(DP_CTRL_STAT) & power_ack == power_ack:
                return False
        except TransferError:
            pass

        dp._invalidate_cache()
        for ap in dp.aps.values():
            if isinstance(ap, MEM_AP):
                ap._invalidate_cache()

        if isinstance(probe, CMSISDAPProbe):
            dp._swd_reset()
        else:
            try:
                probe._link.coresight_configure()
            except JLinkException as error:
                raise ProbeError(str(error)) from error
        if probe.read_dp(DP_IDR) != dp.dpidr.idr:
            raise ProbeError("SWD 重同步后读到的调试端口 ID 已变化。")

        dp.clear_sticky_err()
        dp.write_reg(DP_CTRL_STAT, CDBGPWRUPREQ | CSYSPWRUPREQ | MASKLANE | TRNNORMAL)
        with Timeout(0.1, 0.005) as timeout:
            while timeout.check():
                if dp.read_reg(DP_CTRL_STAT) & power_ack == power_ack:
                    return True
        raise ProbeError("SWD 重同步后调试端口未确认上电。")
    finally:
        dp.unlock()


def _guard_dp_select_locking(dp: Any) -> None:
    from pyocd.core.exceptions import ProbeError
    from pyocd.coresight.dap import (
        ADIVersion, DP_ABORT, DP_SELECT, DP_RDBUFF, DPADDR_MASK,
        DPADDR_DPBANKSEL_MASK, DPADDR_DPBANKSEL_SHIFT,
        SELECT_AP_MASK, SELECT_APADDR_MASK, SELECT_DPBANKSEL_MASK,
    )

    def write_select_locked(mask: int, value: int) -> bool:
        dp.lock()
        try:
            dp._write_dp_select(mask, value)
        except BaseException:
            dp.unlock()
            raise
        return True

    @wraps(dp._select_ap)
    def select_ap(addr: int) -> bool:
        if dp._probe_managed_ap_select:
            return False
        if dp.adi_version == ADIVersion.ADIv5:
            mask = SELECT_AP_MASK
        elif dp.adi_version == ADIVersion.ADIv6:
            mask = SELECT_APADDR_MASK
        else:
            raise AssertionError("invalid ADI version")
        return write_select_locked(mask, addr & mask)

    @wraps(dp._set_dpbanksel)
    def set_dpbanksel(addr: int, is_write: bool) -> bool:
        ignored = ((DP_SELECT, DP_RDBUFF) if dp._is_dpv3 and not is_write
                   else (DP_ABORT, DP_SELECT, DP_RDBUFF))
        if (addr & DPADDR_MASK) in ignored:
            return False
        bank = (addr & DPADDR_DPBANKSEL_MASK) >> DPADDR_DPBANKSEL_SHIFT
        if dp._probe_managed_dpbanksel:
            if bank and not dp._probe_supports_dpbanksel:
                raise ProbeError("probe does not support banked DP registers")
            return False
        return write_select_locked(SELECT_DPBANKSEL_MASK, bank)

    # Upstream acquires these locks before the caller can set did_lock. A
    # failed SELECT write must release its own lock, including during recovery.
    dp._select_ap = select_ap
    dp._set_dpbanksel = set_dpbanksel
