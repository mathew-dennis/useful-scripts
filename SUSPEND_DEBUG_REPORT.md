# SM8250 (Samsung Galaxy S20 FE `SM-G780G` / `r8q`) Deep-Sleep Debugging Report

**Device:** Samsung Galaxy S20 FE (`SM-G780G`, board `r8q`, Qualcomm Snapdragon 865 / SM8250)  
**OS / Build:** Droidian (Halium) test build over Kernel `4.19` (`arch/arm64/configs/vendor/samsung-rq8-halium_defconfig`)  
**Debug Setup:** Wireless SSH over `wlan0` with no physical USB cable connected (`/sys/class/power_supply/usb/online = 0`)

---

## 1. What the Issue Was

### Initial Symptom
Triggering deep sleep manually (`echo mem > /sys/power/state`) consistently failed after **5.5 s – 9.7 s** during the `dpm_suspend` phase:
- `echo mem > /sys/power/state` exited with `sh: echo: I/O error` (`rc=1`).
- `/sys/kernel/debug/suspend_stats` incremented `fail` and `failed_suspend` with `last_failed_errno: -16` (`-EBUSY`), `last_failed_step: suspend`, and an **empty `last_failed_dev`**.
- `dmesg` printed `PM: suspend of devices aborted after 5491..9700 msecs` and `PM: Some devices failed to suspend, or early wake event detected`, with **no** `PM: Device <X> failed to suspend` line and **no** `Pending Wakeup Sources:` message.

### Why the Kernel Hid the Culprit
1. **Why no `PM: Wakeup pending` / `Pending Wakeup Sources` log appeared:**  
   Writing `mem` directly to `/sys/power/state` without first reading and writing `/sys/power/wakeup_count` leaves `events_check_enabled == false` (`drivers/base/power/wakeup.c:40, 892-917`). The `pr_info("PM: %s\n", suspend_abort)` log in `pm_wakeup_pending()` is gated behind `events_check_enabled`, so it stayed silent.
2. **Why `last_failed_dev` was empty with `-EBUSY` (`-16`):**  
   Even when `events_check_enabled` is `false`, `pm_wakeup_pending()` (`drivers/base/power/wakeup.c:915`) still returns `true` if `atomic_read(&pm_abort_suspend) > 0` — which is incremented **only** by `pm_system_wakeup()` (`hard = true` wakeup events). Inside `__device_suspend()` (`drivers/base/power/main.c:1778-1781`), `pm_wakeup_pending()` sets `async_error = -EBUSY` and breaks out of the `dpm_suspend()` loop **without** calling `dpm_save_failed_dev()`.

### Four Interacting Root Causes
1. **RCU Grace-Period Stall in `cpufreq_suspend()` (5.5 s – 9.7 s pre-device stall)**
   - Halium's Android container `init` sets `/sys/kernel/rcu_normal = 1` after boot (`kernel/ksysfs.c:152-185`).
   - During suspend, `rcu_pm_notify()` (`kernel/rcu/tree.c:3897-3905`) calls `rcu_expedite_gp()`, **but `rcu_gp_is_normal()` (`kernel/rcu/update.c:145-154`) lets `rcu_normal = 1` override `rcu_expedite_gp()`**.
   - As a result, `_synchronize_rcu_expedited()` (`kernel/rcu/tree_exp.h:663-666`) falls back to normal `__wait_rcu_gp()` waiting on `rcuos/*` kthreads.
   - Because userspace tasks are already frozen and `samsung-rq8-halium_defconfig` enables `CONFIG_RCU_FAST_NO_HZ=y` and `CONFIG_RCU_NOCB_CPU=y` (lines 13–14), each normal RCU grace period stretches to **1.4 s – 3.3 s**.
   - `dpm_suspend()` calls `cpufreq_suspend()` *before* suspending a single device (`drivers/base/power/main.c:1910`), which runs `sugov_stop() -> synchronize_sched()` sequentially across all 3 SM8250 CPU policies (`policy0`, `policy4`, `policy7`), stalling `dpm_suspend` for **5.5 s – 9.7 s** before Device #1 is reached.
2. **SDX55 5G Modem MHI QRTR Hard Wakeups (`qrtr_3`)**
   - Inbound QMI control packets from the external SDX55 modem over PCIe MHI invoke `qcom_mhi_qrtr_dl_callback() -> qrtr_endpoint_post() -> pm_wakeup_ws_event(node->ws, qrtr_wakeup_ms, true)` (`net/qrtr/mhi.c:42-55`, `net/qrtr/qrtr.c:880`).
   - Because `cpufreq_suspend()` stalled for 6–10 seconds *before* PCIe/MHI devices were suspended, routine modem QMI traffic inevitably arrived mid-stall, called `pm_system_wakeup()` (`hard = true`), and aborted `dpm_suspend`.
3. **Wi-Fi (`qcacld-3.0`) Scan Self-Abort & Cleared WoWLAN**
   - Disconnecting `wlan0` (`nmcli device disconnect wlan0`) leaves `wlan0` `UP` and `wpa_supplicant` scanning. In `qcacld-3.0`, `qdf_wake_lock_timeout_acquire()` (`drivers/staging/qca-wifi-host-cmn/qdf/linux/src/qdf_lock.c:337`) calls `pm_wakeup_ws_event(..., true)` (`hard = true`). When WLAN's suspend handler cancels an in-progress scan, `wlan_cfg80211_scan_done_callback()` (`drivers/staging/qca-wifi-host-cmn/os_if/linux/scan/src/wlan_cfg80211_scan.c:1108-1112`) acquires a 1000 ms `scan_wake_lock` (`hard = true`), self-aborting suspend.
   - When `wlan0` is left connected, standard Linux NetworkManager clears `wiphy->wowlan_config` to `NULL` unless `802-11-wireless.wake-on-wlan` is enabled, causing `wiphy_suspend()` (`net/wireless/sysfs.c:109`) to force deauthentication (`cfg80211_leave_all()` / `WLAN_REASON_DEAUTH_LEAVING`) on every suspend.
4. **Droidian Test-Build Forced USB RNDIS (`a600000.ssusb`)**
   - Because this is a Droidian test build, boot scripts keep RNDIS always active by binding `/sys/kernel/config/usb_gadget/g1/UDC` to `a600000.dwc3` **and** writing `peripheral` to `/sys/bus/platform/devices/a600000.ssusb/mode`.
   - In `mode_store()` (`drivers/usb/dwc3/dwc3-msm.c:3990-4010`), writing `peripheral` forces `mdwc->vbus_active = true` (`B_SESS_VLD`) and holds an active `pm_runtime_get_sync()` vote in `DRD_STATE_PERIPHERAL` even when `usb/online` is `0` and `g1/UDC` is unbound.
   - Once the RCU/QRTR/WLAN blockers were cleared, `dwc3_msm_pm_suspend()` immediately rejected suspend at 61 ms with `msm-dwc3 a600000.ssusb: Abort PM suspend!! (USB is outside LPM)` (`error -16`).

### Non-Blocking Side Observations Noted During Debugging
- **`sdhci_msm 8804000.sdhci` (`GPIO_77 already requested`, `-22` on resume):** `arch/arm64/boot/dts/samsung/r8q/kona-sec-r8q-r03.dtsi:22` defines `cd-gpios = <&tlmm 77 GPIO_ACTIVE_HIGH>` on `&sdhc_2`, colliding with `sdc2_cd_on` in `sdhc_2`'s active pinctrl state (`drivers/mmc/host/sdhci-msm.c:1750`). Occurs during resume and did **not** block deep sleep.
- **`pm8150_rtc` activating once per second (`sync_hw_clock -> rtc_set_ntp_time -> rtc_set_time`):** Uses `pm_stay_awake()` (`hard = false`), so it does not increment `pm_abort_suspend` during `echo mem > /sys/power/state`.

---

## 2. What Failed vs. What Worked

### What Failed (and Why)
| Attempt | Result | Why It Failed |
| :--- | :--- | :--- |
| Suspending with Wi-Fi connected (default NM config) | **Failed (`-16` after 8.3–9.7 s)** | `cpufreq_suspend()` stalled ~9.6 s under `rcu_normal=1`; then `wiphy_suspend()` forced `WLAN_REASON_DEAUTH_LEAVING` (no `wowlan_config`) and WLAN suspend/scan wakeups aborted `dpm_suspend`. |
| `nmcli device disconnect wlan0` before `echo mem` | **Failed (`-16` after 5.49 s)** | Left `wlan0` `UP` and `wpa_supplicant` background-scanning; `qrtr_7` and `scan_wake_lock` (`hard=true`) fired during the `cpufreq_suspend()` RCU stall and aborted before Device #1. |
| Column-based `awk` ftrace parser (`$4` timestamp, `$6` device) | **Failed (empty output)** | Process names in ftrace contain spaces (e.g. `<idle>-0`), shifting `$4`, and `$6` only matched the driver/bus word (`platform`) instead of `<driver> <device>`. |
| `function_graph` tracer on `dpm_suspend` | **Failed preflight (did not launch)** | `CONFIG_FUNCTION_TRACER` is enabled in generic `kona_defconfig` (`799`) **but disabled** in `samsung-rq8-halium_defconfig`, so `function_graph` is not in `available_tracers`. |
| `nmcli radio wifi off` alone (with `rcu_normal=1`) | **Failed (`-16` after ~5.6 s)** | Eliminated `scan_wake_lock` and `qrtr_7`, **but** `cpufreq_suspend()` still stalled in `__wait_rcu_gp` and SDX55 modem wakeup `qrtr_3` arrived 2.35 s into the stall. Also `nmcli device connect wlan0` right after `radio wifi on` failed while NM was still initializing `wlan0`. |
| Unbinding `g1/UDC` + `power/control=auto` + `power/wakeup=disabled` on `a600000.ssusb` | **Failed (`-16` at 61 ms, `last_failed_dev: a600000.ssusb`)** | Droidian's test build had set `/sys/bus/platform/devices/a600000.ssusb/mode` to `peripheral`, keeping `mdwc->vbus_active = true` and `runtime_status = active` (`USB is outside LPM`). |

### What Worked (and Why)
| Change | Result | Why It Worked |
| :--- | :--- | :--- |
| Regex `match($0, /[0-9]+\.[0-9]+: /)` ftrace parser | **Worked** | Accurately parsed `dpm_prepare` (2,310 devices) vs `dpm_suspend` (0 `.suspend()` callbacks executed), proving the 5.5–9.7 s stall occurred inside `dpm_suspend()` before Device #6 (`samsung_vib`). |
| `sched_switch` + `sched_waking` (filtered to `P=$$`) + `wakeup_source_activate` + `options/stacktrace=1` | **Worked** | Built-in tracepoints worked without `CONFIG_FUNCTION_TRACER` and captured exact kernel call stacks for both the `__wait_rcu_gp` stall and the `qrtr_3` MHI wakeup. |
| `echo 0 > /sys/kernel/rcu_normal` and `echo 1 > /sys/kernel/rcu_expedited` | **Worked** | Allowed `_synchronize_rcu_expedited()` to run true IPI-expedited grace periods, shrinking `cpufreq_suspend()` from **5.5–9.7 s to < 1 ms** (reaching `ssusb` in 61 ms) and beating background `qrtr_3` modem traffic. |
| `nmcli radio wifi off` during test + `nmcli connection up <UUID>` on exit | **Worked** | Cleanly shut down `wlan0` / `wpa_supplicant` during the test (preventing `scan_wake_lock`) and reliably brought SSH Wi-Fi back up afterward. |
| Unbinding `g1/UDC` **+** `echo none > /sys/bus/platform/devices/a600000.ssusb/mode` | **Worked (`rc=0`, `success: 1`)** | Cleared `mdwc->vbus_active` (`B_SESS_VLD`) and ran `pm_runtime_put_sync_suspend()`, transitioning `a600000.ssusb` to `runtime_status: suspended` (`DWC3 in low power mode`) so full SoC deep sleep succeeded. |

---

## 3. Steps to Reproduce the Successful Deep-Sleep Result (Including All 3 Scripts)

### Prerequisites
1. **Unplug any USB cable** from the phone (`cat /sys/class/power_supply/usb/online` must read `0`).
2. **Connect over Wi-Fi SSH** (`droidian@SM-G780G`).
3. **Verify your active Wi-Fi NetworkManager connection UUID** (replace `175872cc-6efc-4390-a9e7-960bcedad17e` in Script 2 if yours differs):
   ```bash
   nmcli -t -f NAME,UUID,DEVICE connection show --active
   ```

---

### Script 1: Put USB DWC3 (`a600000.ssusb`) into Low Power Mode (LPM)
Unbinds the RNDIS gadget (`g1/UDC`), enables runtime PM (`auto`), overrides Droidian's forced `peripheral` mode to `none`, and verifies `runtime_status` transitions to `suspended`:

```bash
sudo bash -c '
  echo "" > /sys/kernel/config/usb_gadget/g1/UDC 2>/dev/null || true
  echo auto > /sys/bus/platform/devices/a600000.ssusb/power/control
  echo none > /sys/bus/platform/devices/a600000.ssusb/mode
  sleep 2
  head -v \
    /sys/class/power_supply/usb/online \
    /sys/bus/platform/devices/a600000.ssusb/mode \
    /sys/bus/platform/devices/a600000.ssusb/power/control \
    /sys/bus/platform/devices/a600000.ssusb/power/runtime_status
  dmesg | grep -iE "dwc3|ssusb" | tail -8
'
```

**Expected output before proceeding:**
- `/sys/class/power_supply/usb/online` = `0`
- `/sys/bus/platform/devices/a600000.ssusb/mode` = `none`
- `/sys/bus/platform/devices/a600000.ssusb/power/runtime_status` = **`suspended`**

---

### Script 2: Create `~/stest.sh` and Launch the Detached Deep-Sleep Test
Saves the test script persistently at `/home/droidian/stest.sh` (`~/stest.sh`) so it survives reboots, runs preflight checks (ensuring `a600000.ssusb` is `suspended` and RCU/ftrace/RTC paths exist before touching Wi-Fi), launches the test detached from your SSH session, and logs out cleanly.

> **Action required on launch:** Once you see **`LAUNCHING OK`**, press the phone's physical **Power button once within 15 seconds** (to turn the display off if awake), then wait **~75 seconds** for the 45-second RTC alarm to wake the phone and reconnect Wi-Fi.

```bash
WIFI_UUID="175872cc-6efc-4390-a9e7-960bcedad17e"

cat << EOF > /home/droidian/stest.sh
P=\$\$
T=/sys/kernel/debug/tracing
echo "suspend_pid=\$P rcu_before=\$(cat /sys/kernel/rcu_normal)/\$(cat /sys/kernel/rcu_expedited)"
echo 0 > /sys/kernel/rcu_normal
echo 1 > /sys/kernel/rcu_expedited
echo 0 > \$T/tracing_on
echo nop > \$T/current_tracer
echo > \$T/trace
echo 4096 > \$T/buffer_size_kb
echo 0 > \$T/events/enable
echo "prev_pid == \$P || next_pid == \$P" > \$T/events/sched/sched_switch/filter
echo "pid == \$P" > \$T/events/sched/sched_waking/filter
echo 1 > \$T/options/stacktrace
echo 1 > \$T/events/power/suspend_resume/enable
echo 1 > \$T/events/power/wakeup_source_activate/enable
echo 1 > \$T/events/sched/sched_switch/enable
echo 1 > \$T/events/sched/sched_waking/enable
echo disabled > /sys/bus/platform/devices/a600000.ssusb/power/wakeup
echo 0 > /sys/class/rtc/rtc0/wakealarm
echo +45 > /sys/class/rtc/rtc0/wakealarm
sleep 15
nmcli radio wifi off
sleep 5
cat /sys/kernel/debug/wakeup_sources > /home/droidian/ws_pre.txt
date +%T > /home/droidian/s_start
echo 1 > \$T/tracing_on
echo mem > /sys/power/state
echo rc=\$? > /home/droidian/s_rc
echo 0 > \$T/tracing_on
date +%T > /home/droidian/s_end
cat \$T/trace > /home/droidian/trace.txt
echo 0 > \$T/options/stacktrace
echo 0 > \$T/events/enable
echo 0 > \$T/events/sched/sched_switch/filter
echo 0 > \$T/events/sched/sched_waking/filter
echo 1408 > \$T/buffer_size_kb
cat /sys/kernel/debug/wakeup_sources > /home/droidian/ws_post.txt
nmcli radio wifi on
sleep 8
nmcli connection up ${WIFI_UUID} >/dev/null 2>&1 || true
echo enabled > /sys/bus/platform/devices/a600000.ssusb/power/wakeup
EOF
chmod +x /home/droidian/stest.sh

sudo -v \
  && test -f /home/droidian/stest.sh \
  && grep -q '^suspended$' /sys/bus/platform/devices/a600000.ssusb/power/runtime_status \
  && sudo ls \
       /sys/kernel/rcu_normal \
       /sys/kernel/rcu_expedited \
       /sys/bus/platform/devices/a600000.ssusb/power/wakeup \
       /sys/class/rtc/rtc0/wakealarm \
       /sys/kernel/debug/tracing/events/sched/sched_switch/enable \
       /sys/kernel/debug/tracing/events/sched/sched_waking/enable \
       /sys/kernel/debug/tracing/events/power/wakeup_source_activate/enable \
       /sys/kernel/debug/tracing/options/stacktrace >/dev/null \
  && sudo rm -f /home/droidian/s_start /home/droidian/s_end /home/droidian/s_rc /home/droidian/ws_pre.txt /home/droidian/ws_post.txt /home/droidian/trace.txt /home/droidian/s.log \
  && sudo sh -c 'cat /sys/kernel/debug/suspend_stats > /home/droidian/before.txt' \
  && echo "LAUNCHING OK" \
  && sudo sh -c 'setsid nohup sh /home/droidian/stest.sh >/home/droidian/s.log 2>&1 </dev/null &' \
  && exit \
  || echo "PREFLIGHT FAILED - NOTHING LAUNCHED (check ssusb runtime_status)"
```

#### Re-running `~/stest.sh` after a reboot (without recreating the file)
Once `/home/droidian/stest.sh` exists, after a reboot you only need to run **Script 1** (to put `a600000.ssusb` into LPM) and then launch `~/stest.sh` directly:
```bash
sudo -v && test -f /home/droidian/stest.sh && grep -q '^suspended$' /sys/bus/platform/devices/a600000.ssusb/power/runtime_status && sudo rm -f /home/droidian/s_start /home/droidian/s_end /home/droidian/s_rc /home/droidian/ws_pre.txt /home/droidian/ws_post.txt /home/droidian/trace.txt /home/droidian/s.log && sudo sh -c 'cat /sys/kernel/debug/suspend_stats > /home/droidian/before.txt' && echo "LAUNCHING OK" && sudo sh -c 'setsid nohup sh /home/droidian/stest.sh >/home/droidian/s.log 2>&1 </dev/null &' && exit || echo "PREFLIGHT FAILED - NOTHING LAUNCHED (check ssusb runtime_status)"
```

---

### Script 3: Verify Deep-Sleep Success, Kernel Logs, and Trace Timeline
Reconnect over SSH after ~75 seconds and run:

```bash
sudo bash -c '
  cat /home/droidian/s_start /home/droidian/s_end /home/droidian/s_rc /home/droidian/s.log
  diff /home/droidian/before.txt /sys/kernel/debug/suspend_stats
  dmesg | grep -E "PM: (suspend|Preparing|Syncing|Suspending|Some devices|late|noirq|resume|Finishing)|Freezing|Abort|Resume caused|failed to suspend" | tail -25
  echo "--- Trace summary:"
  grep -E "suspend_resume:|wakeup_source_activate:" /home/droidian/trace.txt | head -40
'
```

#### Verified Successful Output Reference (`19:46:26 -> 19:46:51` Run)
- **`rc=0`** and `suspend_stats` diff shows **`success` incremented by `+1`** (`< success: 0` -> `> success: 1`).
- **`dmesg` confirms full suspend & RTC wakeup:**
  ```text
  PM: Suspending system (deep)
  PM: suspend of devices complete after 2259.885 msecs
  PM: late suspend of devices complete after 2.970 msecs
  PM: noirq suspend of devices complete after 3.217 msecs
  PM: noirq resume of devices complete after 9.459 msecs
  PM: resume of devices complete after 32.088 msecs
  PM: Finishing wakeup.
  Resume caused by IRQ 326, pm8xxx_rtc_alarm
  ```
- **Trace summary confirms all secondary CPUs offlined and `CLOCK_MONOTONIC` froze in `machine_suspend[3]`:**
  ```text
  1383.717778: suspend_resume: CPU_OFF[1] begin  ...  1383.779419: suspend_resume: CPU_OFF[7] end
  1383.779537: suspend_resume: syscore_suspend[0] begin
  1383.779548: suspend_resume: syscore_suspend[0] end
  1383.779548: suspend_resume: machine_suspend[3] begin
  1383.779548: suspend_resume: machine_suspend[3] end
  1383.779548: suspend_resume: syscore_resume[0] begin
  ```

---

## 4. Optional: Restoring USB RNDIS & Cleaning Up Test Files

To re-enable Droidian's USB RNDIS gadget without rebooting:
```bash
sudo bash -c '
  echo peripheral > /sys/bus/platform/devices/a600000.ssusb/mode
  echo a600000.dwc3 > /sys/kernel/config/usb_gadget/g1/UDC
'
```

To remove temporary run logs from `/home/droidian` (while keeping `/home/droidian/stest.sh` intact):
```bash
sudo rm -f /home/droidian/s_start /home/droidian/s_end /home/droidian/s_rc \
  /home/droidian/s.log /home/droidian/before.txt /home/droidian/ws_pre.txt \
  /home/droidian/ws_post.txt /home/droidian/irq_pre.txt /home/droidian/irq_post.txt \
  /home/droidian/trace.txt
```
