# Traeger API reference

Endpoint notes for the Traeger family (Traeger Cloud Agent, Traeger Grill, My Traeger). Last updated 2027-01-01.
Every endpoint and message we know of, whether the drivers use it today or not. No real tokens, ids or account details.

**Used**: a driver calls it today. **Not used**: known, not called. **Confirmed**: seen working with a real grill (date). **Simulated**: only in the test harness.

## Transport and auth

- No official Traeger API. The drivers use the cloud the Traeger app uses. It can change without notice.
- Two endpoint sets, picked by the agent's **API Endpoints** property (Auto tries the last one that worked first):
  - **Current** (2026): auth `https://auth-api.iot.traegergrills.io`, REST `https://mobile-iot-api.iot.traegergrills.io`.
  - **Legacy** (before 2026): auth AWS Cognito `https://cognito-idp.us-west-2.amazonaws.com/` (user pool app client id is in the source), REST `https://1ywgyc65d1.execute-api.us-west-2.amazonaws.com/prod`.
- Auth result is an **id token** (JWT) with an expiry in seconds. Sent as the raw `Authorization` header value (no "Bearer"), with `Content-Type: application/json` and `Accept-Language: en-us`. The agent renews it 2 minutes before expiry, and on a 401/403 it gets a new token and retries once.
- Live status: MQTT 3.1.1 over a secure WebSocket to AWS IoT, using a pre-signed URL from the REST API.
- All temperatures are in the grill's own unit (`units` field); the drivers convert.

## Auth endpoints

### POST auth-api.iot.traegergrills.io/tokens (Current)
- Request: JSON `username`, `password`.
- Returns: `idToken` (JWT used as Authorization), `expiresIn` (seconds). Some answers wrap it as `AuthenticationResult.IdToken` / `ExpiresIn`; the agent accepts both.
- Used: yes (agent, sign-in). Confirmed 2026-11-02.

### POST cognito-idp.us-west-2.amazonaws.com/ (Legacy)
- Headers: `Content-Type: application/x-amz-json-1.1`, `X-Amz-Target: AWSCognitoIdentityProviderService.InitiateAuth`.
- Request: `AuthFlow` = `USER_PASSWORD_AUTH`, `ClientId`, `AuthParameters.USERNAME` / `PASSWORD`.
- Returns: `AuthenticationResult.IdToken`, `ExpiresIn` (also AccessToken and RefreshToken, not used).
- Used: yes, as fallback (Auto or Legacy). Not confirmed on the real account (Current worked first).

## REST endpoints (same paths on both bases)

### GET /users/self
- Returns: the user, with `things[]`: one per grill. Fields used: `thingName` (grill id, used in every other call), `friendlyName` (name in the app), `deviceTypeId` (model code, e.g. 2106 = Ironwood 650), `grillModel.name` (fallback model name). Other user fields (name, email, settings) are not read.
- Used: yes (agent, grill list after sign-in and on Refresh Grills). Confirmed 2026-11-02.

### POST /mqtt-connections
- Request: no body.
- Returns: `signedUrl` (wss URL to AWS IoT, pre-signed, holds temporary credentials), `expirationSeconds`.
- Used: yes (agent, before each live connection; renewed before it expires). Confirmed 2026-11-02.

### POST /things/{thingName}/commands
- Request: JSON `command` = a command code string (below).
- Returns: HTTP 200 with a small JSON ack; the grill's new state arrives over MQTT.
- Used: yes (agent, every control). Confirmed 2026-11-02 on the Current base.

## Command codes (the `command` string)

| Code | Meaning | Used | Confirmed |
|---|---|---|---|
| `90` | Ask the grill to publish its full status | yes (after MQTT subscribe, Refresh) | 2026-11-02 |
| `11,<temp>` | Set grill temperature (grill's unit) | yes | not yet checked on a real cook |
| `12,<seconds>` | Set cook timer; `12,0` to clear | yes | clear (0) unverified |
| `14,<temp>` | Set probe target | yes | not yet |
| `17` | Shut down (cool-down cycle) | yes | not yet |
| `18` / `19` | Keep Warm on / off | yes | not yet |
| `20` / `21` | Super Smoke on / off | yes | 20 confirmed 2026-11-02 (app followed) |

Whether `11,<temp>` ignites an idle grill is unknown (model/firmware), so the drivers refuse it unless Allow Remote Start = Yes.

## Live updates (MQTT over WebSocket)

- Connect: TLS to the signed URL's host, WebSocket upgrade with subprotocol `mqtt` (Control4 network binding 6001, port 443), then MQTT CONNECT.
- Subscribe QoS 1 to `prod/thing/update/{thingName}` for each grill; the agent sends PUBACK, PINGREQ every 45 s, and reconnects with backoff.
- Message: JSON with sections `status`, `details`, `limits`, `features`, `settings`; each is merged into the agent's copy (partial updates happen).
  - `status`: `connected` (grill online), `system_status` (2 Sleeping, 3 Idle, 4 Igniting, 5 Preheating, 6 Cooking, 7 Custom Cook, 8 Cool Down, 9 Shutdown, 99 Offline), `units` (0 = C, 1 = F), `grill` (grill temp), `set` (set temp), `ambient`, `probe`, `probe_set`, `probe_con` (probe plugged in), `probe_alarm_fired`, `smoke` (Super Smoke), `keepwarm`, `pellet_level` (%), `cook_timer_start` / `cook_timer_end` (epoch seconds), `cook_timer_complete`, `errors` (count), `time`, `acc[]` (accessories; a probe accessory carries `probe.get_temp`, `probe.set_temp`, `con`, used when the top-level probe fields are missing).
  - `limits`: `max_grill_temp` (used for the setpoint range).
  - `features`: `pellet_sensor_connected` (used to tell "no sensor" from 0 %).
  - `details`, `settings`, other `limits` and `features` fields: stored, not used (grill name, firmware, settings the app shows).
- Used: yes. Confirmed 2026-11-02 (connects, status arrives); fields above seen on a real grill 2026-12-30.

## Control4 messages between drivers

Grill / My Traeger to agent (`C4:SendToDevice`):
- `TR_HELLO` `GRILL` = chosen thingName (or empty): link and ask for the list.
- `TR_BYE`: unlink.
- `TR_COMMAND` `DEVICE`, `GRILL`, `ACTION` (`SET_TEMP`, `SET_PROBE`, `SET_TIMER`, `SHUTDOWN`, `SMOKE`, `KEEPWARM`, `REFRESH`), `VALUE`.

Agent to grill drivers:
- `TR_GRILL_LIST`: grills on the account (ids and names) for the Grill property.
- `TR_STATUS`: flattened status: `THING`, `NAME`, `LIVE`, `HAVE`, `CONNECTED`, `SYSTEM_STATUS`, `UNITS`, `GRILL`, `SET`, `AMBIENT`, `PROBE`, `PROBE_SET`, `PROBE_CON`, `PROBE_ALARM`, `SMOKE`, `KEEPWARM`, `PELLET`, `PELLET_SENSOR`, `TIMER_START`, `TIMER_END`, `TIMER_DONE`, `ERRORS`, `TIME`, `MAX_TEMP`.
- `TR_ERROR` `MESSAGE`.

My Traeger page to its driver: `PANEL` command with actions `SET_TEMP`, `MODE`, `KEEP_WARM`, `PROBE_PRESET`, `PROBE_TARGET`, `TIMER`, `LOG`, `GET_STATE`; the driver answers through the `PANEL_STATE` variable (JSON).

Driver Hub: every driver registers with the hub; reports Status Report and Grill Raw Status (agent), Grill Report (grill drivers), My Traeger Page State.

## Known, not used

- Cognito tokens' `RefreshToken`: not used; the agent signs in again with the password.
- Grill settings, custom cook programs, firmware update info and the app's recipe/cook history APIs exist in the app but are not mapped here.
