# Control4 drivers for Traeger WiFire grills

These drivers connect Traeger WiFire pellet grills to a Control4 system through the Traeger cloud. They work on the same account as the Traeger app. Each grill shows up either as a thermostat (**Traeger Grill**) or as a full grill page (**My Traeger**). Choose one per grill. You can see grill, probe and pellet status, change the set temperature, run Super Smoke and Keep Warm, and use grill events in programming, for example an announcement when the probe reaches its target.

> These drivers are unofficial. They are not made, endorsed or supported by Traeger or by Snap One / Control4. Traeger and WiFire are trademarks of their owners. Traeger does not publish an API, and these drivers can stop working if Traeger changes its cloud.

## Drivers in this repo

| Driver | File | Type | Version | Status | What it does |
|---|---|---|---|---|---|
| Traeger Cloud Agent | `traeger_cloud_agent.c4z` | Agent | 2027.01.01.3 | beta | Signs in to the Traeger account, lists the grills, keeps one live-update connection for all of them and sends commands |
| Traeger Grill | `traeger_grill.c4z` | thermostatV2 | 2027.01.01.3 | beta | One per grill, thermostat style. Grill temperature, set temperature, modes, Extras, hold, events and variables |
| My Traeger | `my_traeger.c4z` | UI button (web page) | 2027.01.01.3 | beta | One per grill, full-page style. The grill page, a tile icon that follows the grill state, plus the same events, variables, commands and keypad buttons |

Status is the release status the updater sees in `releases.json` (beta, release candidate or stable). `python3 tools/readme_status.py` checks this table against it, and `--fix` updates it.

Use **Traeger Grill** or **My Traeger** for a grill, not both. They can run side by side on the same grill if you really want both screens.

## Features

- **My Traeger page (My Traeger driver):** a full page for the grill: a Grill card (state, set temperature, grill temperature in a ring), Timer and Probe cards, Super Smoke / Keep Warm / Shut Down buttons and a Pellets bar. Tap a card to change it. While cooking, a smoke and flame background climbs the page as the grill heats. Controls show only when the grill can use them (set temperature, Cook/Smoke and Keep Warm while cooking, probe target while the probe is plugged in, timer while cooking, Shut Down with a second tap, Start only when remote start is allowed).
- **Thermostat screen:** the current temperature is the grill temperature and the setpoint is the grill's set temperature (165 F up to the grill's maximum).
- **Modes:** Off, Cook and Smoke. Smoke turns Super Smoke on and limits the setpoint to 225 F. Off shuts the grill down and starts its cool-down.
- **Extras:** Super Smoke and Keep Warm buttons, plus a probe target list of meat doneness presets (beef and lamb rare to well done, pork, poultry, fish, ground meat, ribs, brisket, pulled pork).
- **Hold:** the thermostat hold sets the grill's cook timer, from 30 minutes to 12 hours or until a set time. **When Timer Ends** can alert only, switch to Keep Warm or shut the grill down.
- **Status:** grill state, grill and ambient temperature, probe temperature and target, timer, pellet level (on grills with a pellet sensor), Super Smoke and Keep Warm.
- **Events:** Cooking Started, Preheat Complete, Set Temperature Reached, Probe Close to Target (degrees set in Properties, default 5), Probe Target Reached, Timer Done, Pellets Low (level set in Properties), Cool Down Started, Grill Off, Super Smoke On/Off, Keep Warm On/Off, Grill Online/Offline, Grill Error, Command Failed.
- **Programming commands:** Set Mode, Set Grill Temperature, Set Probe Target, Set Probe Preset, Set Timer, Set Hold, Super Smoke, Keep Warm, Shut Down.
- **Keypad buttons:** Super Smoke and Keep Warm toggle buttons with LED feedback.
- **Fahrenheit or Celsius:** follows the grill's own setting, or can be fixed in Properties. Programming values are always in F.
- **Live updates:** status is pushed from the Traeger cloud (MQTT over a secure WebSocket). There is no polling.
- **Remote start safety:** Cook or Smoke on an idle grill is refused unless **Allow Remote Start** is set to Yes.
- **Debug Mode:** off by default, and turns itself off after 10 minutes.
- **Updates from this repo**, and reports to the THEORY Driver Hub when it is installed (see below).

## Graphics

### Icons

![Composer and Navigator icons used by these drivers](docs/icons.png)

Built from the published `.c4z` files with `python3 tools/icon_sheet.py`. Run it again after changing any icon.

### Page preview

<img src="docs/page-preview.png" alt="My Traeger page while cooking and idle" width="420">

_Rendered with sample data._

## Tested equipment

Only what was confirmed on real hardware is listed here.

| Model | Type | Firmware | Driver version | Verified | Notes |
|---|---|---|---|---|---|
| Traeger Ironwood 650 (WiFire, cloud device type 2106) | Pellet grill, 500 F max, pellet sensor, Super Smoke | Firmware 02.02.05, config 06.010, Traeger app 3.29.0 (1885) | Agent 2026.12.30.1 | Sign-in with the current Traeger endpoints, grill list, live updates, status (state, temperatures, pellet level) | |
| Same grill | | Firmware 02.02.05 | 1.0.0 (before date versions) | Super Smoke on from Control4 (the Traeger app followed) | |

Control4 controller tested: CORE 3 running OS 4.3.0

## Untested or partly tested

These follow the same cloud protocol but have not been confirmed on a grill yet. Reports are welcome.

| Feature | Status | Notes |
|---|---|---|
| Set temperature from Control4 | Untested | Command `11,<temp>` |
| Probe target and doneness presets | Untested | Command `14,<temp>`. The Extras list's reply format is not documented, so any reply naming a preset is accepted |
| Cook timer / hold | Untested | Command `12,<seconds>`. Hold Off sends a 0-second timer, which is expected but not confirmed to clear it |
| Keep Warm, Super Smoke off, Shut Down | Untested | Commands `18`/`19`, `21`, `17` |
| Remote start of an idle grill | Untested | Off by default. Whether a grill ignites from a set-temperature command depends on model and firmware |
| Legacy endpoints (AWS Cognito sign-in) | Untested | Used only if the current endpoints fail |
| Celsius grills | Untested | Converted in the driver |
| Grills without a pellet sensor | Untested | Pellet level shows "No pellet sensor" |
| Thermostat Extras and hold on the Control4 apps | Untested | |
| My Traeger driver | Untested | New in 2026.12.30.7 (driver 2026.12.30.1); state icons from driver 2026.12.30.2 |

## Known limitations

- Status only arrives over the live connection. While it is down, values can be stale. The agent says so and keeps retrying.
- Super Smoke only works at 225 F or lower, and only on grills that have it.
- The Traeger cloud is undocumented and can change without notice.

## Requirements

- Control4 OS 3.3.0 or later
- A Traeger app account with email and password sign-in, with the grill already set up in the app. Accounts made with Apple or Google sign-in need a password set in the Traeger app first.
- Internet access from the controller (HTTPS and secure WebSocket on port 443)

## Installation

1. Download both `.c4z` files from the newest folder in [`c4z/`](c4z/).
2. In Composer Pro, add **Traeger Cloud Agent** under Agents.
3. In the agent's Properties, enter the Traeger app email and password. It signs in by itself. Check **Account Status**, **Grills Found** and **Live Updates**.
4. For each grill, add either **Traeger Grill** (thermostat) or **My Traeger** (full page, shown under Comfort), and choose the grill in its **Grill** property. With one grill on the account, it is chosen automatically.
5. Set **Allow Remote Start** only if lighting the grill unattended is safe where it stands. Refresh Navigators.

## Updates

Both drivers check this repo's `releases.json`. **Current Version** shows what is installed and **Server Version** the newest stable release. **Available Versions** lists every newer release, beta included; pick one and run **Install Selected Version**, or run **Update to Latest Stable**. **Automatic Updates** is off by default. When on, it installs stable releases once they have been stable for **Stable Days**, between 2 and 5 AM. Downloads are checked against their SHA-256 first.

**Traeger Grill 2026.12.30.2 to .6 (withdrawn)** had the grill page built into the thermostat driver. The page is now the separate My Traeger driver. If you added a grill driver with one of those builds, delete it and add either Traeger Grill 2026.12.30.7 or My Traeger, so no stray page tile is left behind. Copies still on 2026.12.30.1 can simply update. Update the agent to 2026.12.30.2 so it finds My Traeger drivers straight away.

Versions are dates: `YYYY.MM.DD.N` (build date and build number that day). Release status (beta, stable and so on) is kept separately in `releases.json`.

## Driver Hub

If the THEORY Driver Hub agent ([control4-driver-hub](https://github.com/theoryav/control4-driver-hub)) is installed, both drivers report to it while its server is on: log lines, state, and read-only reports (agent: **Status Report**, **Grill Raw Status**; grill: **Grill Report**). Passwords, tokens and signed addresses are never included, and grill ids are shortened.

## Adding a new grill or feature

- **Agent** (`src/agent/driver.lua`): sign-in (`Login`, `APIS`), grill list (`LoadGrills`), live updates (MQTT over WebSocket, topic `prod/thing/update/<grill>`), and the command codes in `CODES`. `StatusParams` turns the cloud status into the message sent to each grill driver.
- **Grill driver** (`src/grill/driver.lua`): maps that status to the thermostat proxy. Grill states are in `STATES`, the setpoint range in `MIN_F` and `SMOKE_MAX_F` (the maximum comes from the grill's own limit), doneness presets in `PROBE_PRESETS`, and hold lengths in `HOLDS`.

To report a model or a problem:

1. Install the drivers and start the grill.
2. On the agent's Actions tab, or through the Driver Hub, run **Grill Raw Status**. It shows the grill's last status from the cloud, with tokens removed and the grill id shortened.
3. Open an issue with the grill model, what works, what doesn't, and that report.
4. Or change the tables above, run the tests, and open a pull request.

## Reporting problems

Open an issue with: driver versions, Control4 OS version, grill model, what you expected, what happened, and the Lua output with Debug Mode on (or the Driver Hub reports). Remove anything personal, such as email addresses and grill serial numbers, before posting.

## Repository layout

| Path | What |
|---|---|
| `c4z/<version>/` | Built drivers for each release |
| `releases.json` | Release list read by the updater (status, stable date, file URLs, SHA-256) |
| `src/agent/`, `src/grill/`, `src/mytraeger/` | Driver source, with the `hub_reporter.lua` and `theory_updater.lua` add-ons |
| `src/test_harness.lua` | Simulated controller and Traeger cloud (Lua 5.1 + lua-cjson) |
| `tools/releases.py` | Adds releases to `releases.json` and changes their status |

## Building from source

```
cd src/agent && zip -X -r ../../traeger_cloud_agent.c4z driver.xml driver.lua hub_reporter.lua theory_updater.lua www
cd ../grill  && zip -X -r ../../traeger_grill.c4z driver.xml driver.lua hub_reporter.lua theory_updater.lua www
cd ../mytraeger && zip -X -r ../../my_traeger.c4z driver.xml driver.lua hub_reporter.lua theory_updater.lua www
```

Set `DRIVER_VERSION` in driver.lua and `<version>` in driver.xml (`YYYYMMDDNN`) for every build.

Tests: `cd src && lua5.1 test_harness.lua agent grill mytraeger`

Documentation: each driver's Documentation tab (`src/<driver>/www/documentation.html`) is made by `python3 tools/docgen.py` from `src/<driver>/doc.yaml`, driver.xml and driver.lua. Edit doc.yaml, not the HTML. Run `python3 tools/docgen.py --check` before every build: it fails if any property, action, command, event, variable or connection is not documented, or if the version history doesn't match the driver's version.

## Licence

Copyright (c) 2026-2027 Steven Stogrin and THEORY. Released under the MIT licence, see [LICENSE](LICENSE): anyone may use, change, share or sell this code, as long as the copyright and licence notice stay with it. It comes with no warranty.

The My Traeger page includes the Oswald font (Copyright 2016 The Oswald Project Authors), used under the SIL Open Font License 1.1, which stays with the font instead of MIT. See [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) and `src/mytraeger/www/fonts/OFL.txt`.
