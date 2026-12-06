# CPU, energy and thermal (read-only survey of the SM-X400, 2026-11-24)

Measured over adb (no session running, nothing written):
- policy0 (A55 0-3) and policy4 (A78 4-7): governors `energy_aware conservative powersave performance schedutil`, both on `energy_aware` (Samsung EMS); no `walt`.
  min 533 MHz, max 2002/2400 MHz; the OneOS ceiling is already lifted (`cpufreq_max_limit=-1`). The big cluster spends ~93 % of its time at 533 MHz at rest (64311 vs 4876 ticks at 2.4 GHz).
- EMS: `/sys/kernel/ems/emstune/cur_set` mode=1 (power-scenario) level0; modes 0 normal, 1 power, 2 performance, 3 game, 4 balance, 5 camera; `req_mode`/`req_level` are writable. `ecs/cpus` 0x3f lets ECS sleep cores 6-7.
- cpusets: top-app 0-7, foreground 0-2,4-7, background 0-2. No `/dev/stune`. uclamp is at its defaults.
- idle: WFI + a cluster sleep state on each cluster, none disabled.
- thermal: 8 zones, `step_wise`; BIG passive trip 85 C, hot 120 C; 30-34 C at rest. Skin throttling is the Android HAL's, not the kernel's, and nobody runs it with One UI stopped.
- vm: swappiness 130, zram 8 GB (745 MB used), THP never, dm-* scheduler none, read_ahead 128 kB.

Already measured elsewhere (README): pinning KWin and x400vt to cores 4-7 gave 69.6/69.8 fps, i.e. nothing; `chrt` did not work.

## Candidates (none applied; all reversible from guest_start.sh, restored when One UI comes back)
1. `echo 1344000 > /sys/devices/system/cpu/cpufreq/policy4/scaling_min_freq` while the session runs (back: the value of `cpuinfo_min_freq`, 533000; keep the old value in $STAGE like `cpufreq_max_limit.released`). Removes the climb from 533 MHz on the first frame of an animation; costs heat and battery at rest. To measure: p99 frame time with and without.
2. `echo 2 > /sys/kernel/ems/emstune/req_mode; echo 0 > .../req_level` (back: `echo 1 > req_mode`). First read what `cur_set` becomes.
3. `echo 1 > /sys/kernel/ems/ecs/governos/dynamic/governor_disabled` so no A78 is parked (value semantics not checked).
4. Fewer forks: the OneOS watcher (~71 forks/s) is not ours; our camera/audio `host.sh` already look every 10 s.
5. A thermal ceiling of our own: if the BIG zone passes 70-75 C, lower policy4's `scaling_max_freq` a step (llvmpipe reached 64 C).
Not recommended: VM tuning (no concrete problem), CPU affinity (measured useless).
