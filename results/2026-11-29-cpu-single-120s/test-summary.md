# 2026-11-29 CPU-only 120-second retest

- Load: `fma_probe`, 16 foreground workers, 120 seconds.
- Power source/mode: AC, OMEN MUX performance firmware profile, HWP P-core autonomous mode, maximum fan during test (restored to automatic after).
- CPU package temperature: 55°C at start, 83°C maximum, 80°C at final sample. It never reached 98°C or 100°C.
- RAPL package power: 79.19 W mean, 82.69 W peak across 596 samples;  `MAX_TURBO` status appeared in 595/596 samples.
- Configured PL1/PL2: 115 W / 115 W (MSR and MMIO); these are limits, not measured draw.
- HWP effective frequency samples: P-core mean 4.209 GHz, maximum 4.213 GHz; E-core mean 3.050 GHz, maximum 3.104 GHz.
- Stop rule: only stop at CPU package temperature ≥100°C continuously for 30 seconds. Not triggered; run completed 120.1 seconds.
- OMEN MUX renewal rule active in installed 0.3.6 build 11: ≥98°C continuously for 15 seconds pauses renewals; any valid reading below 98°C clears the timer and resumes renewals. This retest stayed below 98°C, so the pause/recovery branch was not thermally exercised.
- No reboot was required. Original fan mode was automatic and was restored after the load.

CSV files contain the raw RAPL/HWP samples and 1-second temperature/fan observations; no GPU wattage was collected.
