# E2E Knowledge Base (Playwright)

Persistent knowledge for future sessions: environment, PrimeFaces quirks, and the
established test patterns. **Read this before writing or debugging E2E tests** — it
captures lessons that previously cost hours of re-discovery across context resets.

## Environment

| Component | Where | Notes |
|---|---|---|
| Backend (REST) | Docker container `sabi-as`, `http://localhost:8080/sabi` | see `devops/sabi_docker_sdk/docker-compose.yml`; DB client inside the container is `mariadb` (no `mysql` binary) |
| Webclient (JSF) | **runs LOCALLY on `http://localhost:8088`** (NOT in Docker) | this is what E2E targets (`e2e/playwright.config.ts` baseURL); started with the spring-instrument javaagent, see `DEVELOPERS_MANUAL.md` |
| Test user | `sabi@bluewhale.de` / `clibanarius` | tanks: "Nano-Reef" (id 1), "Freshwater" (id 2) |
| UI language | per-user, NOT browser locale | this user = German → all text assertions must be bilingual regexes (`de\|en`) |

**XHTML/CSS changes require a full webclient restart** (no Facelets hot-reload, see AGENTS.md).
Build: `cd sabi-webclient && mvn package -DskipTests` (~1 min). Run:
`cd e2e && npx playwright test <spec>` (30 s timeout per assertion, chromium).

## PrimeFaces `selectOneMenu` — known quirks (why E2E-critical pages avoid it)

> **Version note:** observed on PrimeFaces 15.x (joinfaces 6.1.x, verified 2026-11). The project
> now runs joinfaces 6.2.0 / PrimeFaces 16.x — re-verify these behaviors on PF16 before relying
> on them (especially the `_input` suffix markup in item 5).

1. **Re-selecting an already-selected option fires NO change event.** PF's `selectItem()`
   compares the clicked option value with the current selection; if equal → no behavior
   event → no AJAX POST. A test that clicks the option again hangs on `waitForResponse`
   until timeout (observed: 15 s, then the whole test fails).
2. **Label and hidden select can disagree.** After Escape (or an interrupted interaction),
   PF 15 resets the visible label to the placeholder while the hidden `<select>` keeps its
   value (client-side only, no POST). Any "is it selected?" check must read the hidden
   select's value — never the label text.
3. **Panels are global in the DOM.** Every `selectOneMenu` renders a panel
   (`[id$=":xxx_panel"]`) into the page. When multiple menus exist, a global `.first()`
   locator is ambiguous — scope panel locators per client ID.
4. **`networkidle` races with XHR dispatch.** The AJAX POST for a change event can be
   dispatched after `networkidle` is reached → always register
   `page.waitForResponse(...)` BEFORE the triggering click (`Promise.all` pattern).
5. **Hidden `<select>` carries an `_input` suffix (live-verified 2026-11).** PF 15 renders
   the hidden `<select>` with the client ID **plus `_input`** (e.g.
   `dosingForm:aquarium_input`, `measureform:tankselection_input`) inside a
   `.ui-helper-hidden-accessible` div (`tabindex="-1" aria-hidden="true"`). The menu
   `<div>` keeps the plain client ID (`dosingForm:aquarium`), the label span is
   `..._label`, the panel `[id$=":<field>_panel"]` is appended to `<body>`.
   **Locator for the hidden select: `select[id$=":<field>_input"]`** —
   `select[id$=":<field>"]` matches nothing ("element(s) not found").
   Clicking the label opens the panel with NO POST; clicking an item fires the valueChange
   POST. Items: `li.ui-selectonemenu-item`; option values are locale-independent (tank ID /
   enum name). `p:autoComplete`: use `pressSequentially` (not `fill`) so keyup fires the
   query; panel per field `[id$=":<field>_panel"]` (PF renders ONE panel per
   autocomplete, all present in the DOM → a global `.ui-autocomplete-panel` locator
   violates strict mode on forms with multiple autocompletes), items
   `.ui-autocomplete-item`.

**Decision (007-water-maintenance-tracking, 2026-11):** for pages under E2E test, use plain
`<h:selectOneMenu>` (native `<select>`) instead of `p:selectOneMenu` where deterministic
automation matters. Native select + Playwright `selectOption()` is fully deterministic: no
trigger, no panel, no JS quirk. `p:ajax` still works inside `h:selectOneMenu` (JSF 2.3+
behavior events on standard components; the default event for select components is
`change`). Precedent in the codebase: `tankEditor.xhtml` already uses `h:selectOneMenu`.

Note: a native `<select>` also fires no change event when re-selecting the same value →
keep "skip if already selected" guards in helpers (see `selectTank` in
`maintenanceFlow.spec.ts`).

## Established patterns (`maintenanceFlow.spec.ts` is the reference implementation)

- **`login(page)`**: `/login.xhtml` → fill `#username`/`#password` → click
  `button[type="submit"]` → `networkidle`.
- **`waitForAjaxPost(page)`**: `page.waitForResponse(resp => POST && url contains '<view>.xhtml', 15s)` —
  must be registered BEFORE the triggering click:
  `await Promise.all([waitForAjaxPost(page), button.click()])`, then `networkidle`.
- **JSF client IDs**: form-prefixed (`maintenanceForm:xxx`) → use suffix matchers
  `[id$=":xxx"]`. Native selects are located as `#<formId> select[id$=":componentId"]`.
- **CSS visibility** (AGENTS.md): `expectCssVisible(page, selector)` — bounding-box
  width/height > 0, `display != none`, `visibility != hidden`. Use
  `getBoundingClientRect` (not computed width — inline elements return "auto"/NaN).
- **Messages**: success = `[id$=":maintenanceMessages"] .ui-messages-info`;
  failure = `.ui-messages-warn` / `.ui-messages-error` (PF renders one container per severity).
- **PF checkbox**: click the visible `.ui-chkbox-box` wrapper — the raw input lives in
  `.ui-helper-hidden-accessible` and catches no pointer events.
- **Cleanup**: every test that creates records must delete them again (notes carry a
  `Date.now()` suffix so rows are uniquely findable).
- **No `force: true`, no `page.evaluate(() => el.click())`** (AGENTS.md): real clicks only;
  if an element can't be clicked, that is a bug to fix, not a workaround.

## WebAuthn (passkey) E2E via CDP virtual authenticator

Playwright 1.59 has NO high-level `context.credentials` API (added in 1.61). WebAuthn
is driven via raw CDP: `const cdp = await context.newCDPSession(page)` then
`WebAuthn.addVirtualAuthenticator({ options: { protocol: 'ctap2', ctap2Version: 'ctap2_1',
transport: 'internal', hasResidentKey: true, isUserVerified: true } })` (returns
`{ authenticatorId }`). `transport: 'internal'` = passkey/platform authenticator —
required because the backend sends `authenticatorSelection.authenticatorAttachment: PLATFORM`.

CDP parameter names that differ from intuition (verified against
`e2e/node_modules/playwright-core/types/protocol.d.ts`):
- `WebAuthn.setResponseOverrideBits({ authenticatorId, isBogusSignature: true })`
  → zeros the signature; backend must reject. Call again WITHOUT flags to reset.
- `WebAuthn.removeVirtualAuthenticator({ authenticatorId })` (NOT `{ id }`).
- `WebAuthn.addVirtualAuthenticator({ options: {...} })` (options wrapped, NOT flat).

Strategy (see `passkeyFlow.spec.ts`): register the passkey via the real UI flow in ONE
browser context (the virtual authenticator creates + signs the credential, backend stores
the public key), then logout and passkey-login in the SAME context (credential stays in the
browser; no key extraction / DB access needed). `WebAuthn.enable` is a safe first call.

Backend gotcha (cost 1 failed E2E run): the WebAuthn `rp.id` in creation options MUST be
the origin host (e.g. `localhost`) — webauthn4j's `PublicKeyCredentialRpEntity(id, name)`
constructor order is (id, name). A bogus rp.id makes `navigator.credentials.create()`
hang indefinitely in headless Chromium (status stuck on "busy", no error surfaced).

**WebAuthn wire format vs. API types (cost ~1 h of probing, 2026-12-21):** the backend
options JSON (`/webclient/passkey/*/options` → `optionsJson`) carries `challenge`,
`user.id` (register) and `allow[].id` (login) as **base64url strings**. The WebAuthn API
requires `BufferSource` (Uint8Array) there — passing the parsed JSON directly makes
`navigator.credentials.create()/get()` REJECT with
`TypeError: ... 'challenge' property from 'PublicKeyCredentialCreationOptions': The provided
value is not of type '(ArrayBuffer or ArrayBuffer)'.` The webclient JS therefore MUST
decode with a `base64UrlToBytes()` helper before the ceremony (fixed in login.xhtml +
userProfile.xhtml, Dec 2026). Probe lesson: hand-crafted CDP probe options must use real
`Uint8Array`s (e.g. `new TextEncoder().encode(...)`) or they fail the same way.

**Probe hygiene:** a `.then(okHandler, rejectHandler)` where the reject handler ignores
its argument hides the real rejection reason (observed: "RESOLVED_NULL" that was actually
a rejected promise). Always log `e.name` + `e.message` in probe reject handlers.

**Test user email is EXACTLY `sabi@bluewhale.de`** (4 letters before the @). A typo
(`sabai@...`) makes login fail with a plain 401 and NO error on the page — the form just
re-renders; `waitForURL(/userportal/)` times out.

Known transient anomaly (2026-12-21, unexplained, self-healed): for ~30 min the backend
rejected the CORRECT password with 401 (`BadCredentialsException` in `JWTLoginFilter`),
then accepted it again (3/3 × 202). DB row was stable the whole time (bcrypt-verified).
If E2E login suddenly 401s, wait a few minutes and retry before chasing the code.

**Login options JSON key is `allowCredentials` (not `allow`):** webauthn4j serializes
`PublicKeyCredentialRequestOptions` with the field name `allowCredentials`; login.xhtml
must decode the descriptor ids from `optionsJson.allowCredentials` (a first fix used
`.allow` and silently skipped the decoding → `get()` rejected with "Failed to read the
'id' property from 'PublicKeyCredentialDescriptor'").

**Headless Chromium WebAuthn without an authenticator HANGS:** with NO virtual
authenticator registered, `navigator.credentials.get()`/`create()` never settles
(probe-verified: still pending after 9s, `timeout` option not enforced). To simulate
"a different device" in tests, register a virtual authenticator that holds NO matching
credential — then `get()` rejects in ~70 ms with `NotAllowedError`, which the UI maps
to the localized "cancelled" text.

**Playwright + `window.confirm()` pitfall (cost 1 full E2E run):** `locator.click()`
BLOCKS until a dialog triggered by the click is handled. Waiting for the dialog event
AFTER `await button.click()` therefore deadlocks (test timeout at the click, no dialog
event fires). The listener must be attached BEFORE the click:
`page.once('dialog', d => void d.accept())`, then assert on the captured `d.message()`.
Note: `page.waitForDialog` does not exist in Playwright — the event is `'dialog'`.

## Diagnostic specs (do NOT commit)

The `e2e/tests/` folder may contain temporary diagnostic specs (`diag*.spec.ts`,
`probe*.spec.ts`) — debug artifacts from debugging sessions, excluded from commits.
