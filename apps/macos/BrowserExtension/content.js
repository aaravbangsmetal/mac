/*
 * Mac Browser Bridge - content script (top-level document only).
 *
 * Runs in an isolated world. It reads a compact DOM snapshot and performs a
 * few bounded actions on elements referenced by the most recent snapshot.
 * Page text is data, never code: nothing here evaluates strings as script.
 *
 * Every snapshot carries an opaque documentId (fresh for each document load)
 * and a snapshotId (incremented per snapshot and after every action). Actions
 * must name the exact tab, document and snapshot they were planned against.
 */
(() => {
    "use strict";

    if (globalThis.__macBrowserBridgeInstalled) {
        return;
    }
    globalThis.__macBrowserBridgeInstalled = true;

    const MAX_ELEMENTS = 300;
    const MAX_TEXT = 8000;
    const MAX_NAME = 80;
    const MAX_VALUE = 200;
    const MAX_SELECTION = 500;
    const WAIT_POLL_MS = 100;

    const ACTIONABLE_SELECTOR = [
        "button",
        "a[href]",
        "input:not([type='hidden'])",
        "textarea",
        "select",
        "[role='button']",
        "[contenteditable]:not([contenteditable='false'])",
        "[onclick]",
        "label",
        "summary",
    ].join(",");

    const TEXT_INPUT_TYPES = new Set(["text", "search", "email", "url", "tel"]);
    const BUTTON_INPUT_TYPES = new Set(["submit", "button", "reset", "image"]);
    const PROTECTED_AUTOCOMPLETE = new Set(["current-password", "new-password", "one-time-code"]);
    const SKIP_ANCESTORS = "script,style,noscript,template";

    // Elements addressed by the most recent snapshot. The map is cleared when
    // a new snapshot is taken and after every action, so old refs are rejected.
    let refs = new Map();
    let snapshotId = 0;
    const documentId = createDocumentId();

    function createDocumentId() {
        try {
            if (typeof crypto !== "undefined" && typeof crypto.randomUUID === "function") {
                return crypto.randomUUID();
            }
        } catch (_) {
            // Fall through to getRandomValues or the timestamp fallback.
        }
        try {
            if (typeof crypto !== "undefined" && typeof crypto.getRandomValues === "function") {
                const bytes = new Uint8Array(16);
                crypto.getRandomValues(bytes);
                return Array.from(bytes, (byte) => byte.toString(16).padStart(2, "0")).join("");
            }
        } catch (_) {
            // Fall through to the timestamp fallback.
        }
        return "doc-" + Date.now().toString(36) + "-" + Math.random().toString(36).slice(2);
    }

    function bridgeError(code, message) {
        const error = new Error(message);
        error.bridgeCode = code;
        return error;
    }

    function collapse(value, limit) {
        let text = String(value == null ? "" : value).replace(/\s+/g, " ").trim();
        if (limit > 0 && text.length > limit) {
            text = text.slice(0, Math.max(0, limit - 3)) + "...";
        }
        return text;
    }

    function truncate(value, limit) {
        const text = String(value == null ? "" : value);
        if (limit > 0 && text.length > limit) {
            return text.slice(0, Math.max(0, limit - 3)) + "...";
        }
        return text;
    }

    function inputType(el) {
        const raw = (el.getAttribute("type") || "text").trim().toLowerCase();
        return raw || "text";
    }

    function elementRect(el) {
        const rect = el.getBoundingClientRect();
        return {
            x: Math.round(rect.x),
            y: Math.round(rect.y),
            w: Math.round(rect.width),
            h: Math.round(rect.height),
        };
    }

    function isElementDisabled(el) {
        if (el.getAttribute("aria-disabled") === "true") {
            return true;
        }
        try {
            if (el.matches(":disabled")) {
                return true;
            }
        } catch (_) {
            // Pseudo-class not supported for this element; fall through.
        }
        return typeof el.disabled === "boolean" ? el.disabled : false;
    }

    function isElementVisible(el, rect) {
        if (!el.isConnected) {
            return false;
        }
        if (rect.w <= 0 || rect.h <= 0) {
            return false;
        }
        const style = window.getComputedStyle(el);
        if (!style) {
            return false;
        }
        if (style.display === "none" || style.visibility === "hidden" || style.visibility === "collapse") {
            return false;
        }
        if (parseFloat(style.opacity || "1") === 0) {
            return false;
        }
        if (typeof el.checkVisibility === "function") {
            try {
                if (!el.checkVisibility({ checkOpacity: true, checkVisibilityCSS: true })) {
                    return false;
                }
            } catch (_) {
                // Older engines ignore the options object; the checks above stand.
            }
        }
        return true;
    }

    function accessibleName(el, tag, type) {
        const ariaLabel = el.getAttribute("aria-label");
        if (ariaLabel && ariaLabel.trim()) {
            return collapse(ariaLabel, MAX_NAME);
        }
        const labelledBy = el.getAttribute("aria-labelledby");
        if (labelledBy && labelledBy.trim()) {
            const parts = labelledBy
                .trim()
                .split(/\s+/)
                .map((id) => document.getElementById(id))
                .filter(Boolean)
                .map((node) => collapse(node.innerText || node.textContent || "", 0))
                .filter(Boolean);
            if (parts.length) {
                return collapse(parts.join(" "), MAX_NAME);
            }
        }
        if (el.labels && el.labels.length) {
            const parts = Array.from(el.labels)
                .map((label) => collapse(label.innerText || label.textContent || "", 0))
                .filter(Boolean);
            if (parts.length) {
                return collapse(parts.join(" "), MAX_NAME);
            }
        }
        const placeholder = el.getAttribute("placeholder");
        if (placeholder && placeholder.trim()) {
            return collapse(placeholder, MAX_NAME);
        }
        const title = el.getAttribute("title");
        if (title && title.trim()) {
            return collapse(title, MAX_NAME);
        }
        if (tag === "input" && BUTTON_INPUT_TYPES.has(type)) {
            const label = el.value || el.getAttribute("alt") || "";
            if (label.trim()) {
                return collapse(label, MAX_NAME);
            }
        }
        return collapse(el.innerText || el.textContent || "", MAX_NAME);
    }

    function elementRole(el, tag, type) {
        const explicit = collapse(el.getAttribute("role") || "", 40).toLowerCase();
        if (explicit) {
            return explicit;
        }
        if (tag === "button") {
            return "button";
        }
        if (tag === "a") {
            return "link";
        }
        if (tag === "textarea") {
            return "text area";
        }
        if (tag === "select") {
            return "select";
        }
        if (tag === "label") {
            return "label";
        }
        if (tag === "input") {
            if (type === "password") {
                return "password field";
            }
            if (type === "checkbox") {
                return "checkbox";
            }
            if (type === "radio") {
                return "radio";
            }
            if (BUTTON_INPUT_TYPES.has(type)) {
                return "button";
            }
            if (type === "search") {
                return "search field";
            }
            if (type === "number") {
                return "number field";
            }
            if (type === "range") {
                return "slider";
            }
            if (type === "file") {
                return "file upload";
            }
            return "text field";
        }
        if (el.isContentEditable) {
            return "editable text";
        }
        if (el.hasAttribute("onclick") || tag === "summary") {
            return "button";
        }
        return "control";
    }

    function isSecureInput(tag, type) {
        return tag === "input" && type === "password";
    }

    function isProtectedElement(el, tag, type) {
        if (isSecureInput(tag, type)) {
            return true;
        }
        const autocomplete = (el.getAttribute("autocomplete") || "").trim().toLowerCase();
        if (!autocomplete) {
            return false;
        }
        return autocomplete.split(/\s+/).some((token) => PROTECTED_AUTOCOMPLETE.has(token));
    }

    // Never reads the value of a password or otherwise protected field.
    function valueFor(el, tag, type, protectedField) {
        if (protectedField) {
            return {};
        }
        if (tag === "input") {
            if (type === "checkbox" || type === "radio") {
                return { value: el.checked ? "checked" : "unchecked" };
            }
            if (BUTTON_INPUT_TYPES.has(type) || type === "file" || type === "hidden") {
                return {};
            }
            return { value: truncate(el.value || "", MAX_VALUE) };
        }
        if (tag === "textarea") {
            return { value: truncate(el.value || "", MAX_VALUE) };
        }
        if (tag === "select") {
            const option = el.options && el.selectedIndex >= 0 ? el.options[el.selectedIndex] : null;
            const label = option ? option.label || option.textContent || "" : "";
            return { value: truncate(label, MAX_VALUE) };
        }
        return {};
    }

    function describeElement(el) {
        const tag = el.tagName ? el.tagName.toLowerCase() : "";
        let type;
        if (tag === "input") {
            type = inputType(el);
        } else if (tag === "button") {
            const raw = (el.getAttribute("type") || "submit").trim().toLowerCase();
            type = raw || "submit";
        }
        const rect = elementRect(el);
        const visible = isElementVisible(el, rect);
        const role = elementRole(el, tag, type || "");
        const name = accessibleName(el, tag, type || "");
        const secure = isSecureInput(tag, type || "");
        const protectedField = isProtectedElement(el, tag, type || "");
        const disabled = isElementDisabled(el);
        const { value } = valueFor(el, tag, type || "", protectedField);
        return { tag, type, rect, visible, role, name, secure, protected: protectedField, disabled, value };
    }

    function takeSnapshot() {
        const elements = [];
        const nextRefs = new Map();
        const nodes = document.querySelectorAll(ACTIONABLE_SELECTOR);
        let nextRef = 0;

        for (let index = 0; index < nodes.length && elements.length < MAX_ELEMENTS; index += 1) {
            const el = nodes[index];
            if (!(el instanceof Element)) {
                continue;
            }
            if (el.closest(SKIP_ANCESTORS)) {
                continue;
            }
            const tag = el.tagName.toLowerCase();
            if (tag === "input" && inputType(el) === "hidden") {
                continue;
            }
            const info = describeElement(el);

            nextRef += 1;
            const entry = {
                ref: nextRef,
                role: info.role,
                name: info.name,
                rect: info.rect,
                visible: info.visible,
                enabled: !info.disabled,
                tag: info.tag,
                secure: info.secure,
            };
            if (info.value !== undefined) {
                entry.value = info.value;
            }
            if (info.type !== undefined) {
                entry.type = info.type;
            }
            if (info.protected) {
                entry.protected = true;
            }
            elements.push(entry);
            nextRefs.set(nextRef, {
                el,
                role: info.role,
                name: info.name,
                secure: info.secure,
                protected: info.protected,
            });
        }

        snapshotId += 1;
        refs = nextRefs;

        const body = document.body || document.documentElement;
        const rawText = body ? body.innerText || body.textContent || "" : "";
        let selection = "";
        try {
            selection = collapse(window.getSelection ? window.getSelection().toString() : "", MAX_SELECTION);
        } catch (_) {
            selection = "";
        }

        return {
            snapshotId,
            documentId,
            url: String(window.location.href || ""),
            title: collapse(document.title || "", 300),
            viewport: {
                width: Math.round(window.innerWidth || 0),
                height: Math.round(window.innerHeight || 0),
                scrollX: Math.round(window.scrollX || 0),
                scrollY: Math.round(window.scrollY || 0),
                dpr: window.devicePixelRatio || 1,
            },
            selection,
            elements,
            text: collapse(rawText, MAX_TEXT),
        };
    }

    // Validates the identity an action was planned against. Document mismatch
    // (reload or navigation) is page_changed; snapshot mismatch or a cleared
    // ref map is stale_ref. Both force a fresh snapshot.
    function expectedIdentity(params, options) {
        const settings = options || {};
        const expected = params && params.expected;
        if (!expected || typeof expected !== "object" || Array.isArray(expected)) {
            throw bridgeError("bad_params", "An expected tab, document and snapshot identity is required.");
        }
        if (typeof expected.tabId !== "number" || !Number.isInteger(expected.tabId)) {
            throw bridgeError("bad_params", "expected.tabId is required.");
        }
        if (typeof expected.documentId !== "string" || !expected.documentId) {
            throw bridgeError("bad_params", "expected.documentId is required.");
        }
        if (typeof expected.snapshotId !== "number" || !Number.isInteger(expected.snapshotId) || expected.snapshotId < 0) {
            throw bridgeError("bad_params", "expected.snapshotId is required.");
        }
        if (expected.documentId !== documentId) {
            throw bridgeError("page_changed", "The page changed. Take a fresh browser snapshot.");
        }
        if (expected.snapshotId !== snapshotId) {
            throw bridgeError("stale_ref", "These references are from an older snapshot. Take a fresh browser snapshot.");
        }
        let ref = expected.ref;
        if (settings.requireRef) {
            if (typeof ref !== "number" || !Number.isInteger(ref) || ref < 1) {
                throw bridgeError("bad_params", "A numeric ref from the latest snapshot is required.");
            }
        } else if (ref !== undefined && ref !== null) {
            if (typeof ref !== "number" || !Number.isInteger(ref) || ref < 1) {
                throw bridgeError("bad_params", "ref must be a positive integer.");
            }
        } else {
            ref = undefined;
        }
        return { ref };
    }

    // Rechecks the snapshot stereotype (role and visible name), protected
    // state, enabled state and visibility immediately before acting.
    function resolveTarget(params, options) {
        const settings = options || {};
        const { ref } = expectedIdentity(params, { requireRef: true });
        const stored = refs.get(ref);
        if (!stored) {
            throw bridgeError("unknown_ref", "Unknown element ref. Take a fresh snapshot.");
        }
        const el = stored.el;
        if (!el.isConnected) {
            throw bridgeError("stale_ref", "The element is no longer on the page. Take a fresh snapshot.");
        }
        const info = describeElement(el);
        if (settings.matchName !== false && (info.role !== stored.role || info.name !== stored.name)) {
            throw bridgeError("stale_ref", "The element changed since the snapshot. Take a fresh snapshot.");
        }
        if (info.protected || stored.protected || info.secure || stored.secure) {
            throw bridgeError("protected_field", "Protected fields cannot be changed.");
        }
        if (info.disabled) {
            throw bridgeError("element_disabled", "The element is disabled.");
        }
        if (!info.visible) {
            throw bridgeError("element_hidden", "The element is not visible.");
        }
        return { el, info, ref };
    }

    function bringIntoView(el) {
        try {
            el.scrollIntoView({ block: "center", inline: "center", behavior: "instant" });
        } catch (_) {
            try {
                el.scrollIntoView();
            } catch (__) {
                // Non-scrollable or detached node; visibility is checked next.
            }
        }
    }

    function focusElement(el, preventScroll) {
        if (typeof el.focus !== "function") {
            return false;
        }
        try {
            el.focus({ preventScroll: preventScroll === true });
        } catch (_) {
            try {
                el.focus();
            } catch (__) {
                return false;
            }
        }
        return document.activeElement === el || el.contains(document.activeElement);
    }

    function actionText() {
        const body = document.body || document.documentElement;
        return body ? String(body.innerText || body.textContent || "") : "";
    }

    function observeMutations() {
        let changed = false;
        let observer = null;
        if (typeof MutationObserver === "function" && document.documentElement) {
            try {
                observer = new MutationObserver(() => {
                    changed = true;
                });
                observer.observe(document.documentElement, {
                    subtree: true,
                    childList: true,
                    attributes: true,
                    characterData: true,
                });
            } catch (_) {
                observer = null;
            }
        }
        return {
            didChange: () => changed,
            stop: () => {
                if (observer) {
                    observer.disconnect();
                }
            },
        };
    }

    function nextMutationTurn() {
        return new Promise((resolve) => {
            if (typeof queueMicrotask === "function") {
                queueMicrotask(() => queueMicrotask(resolve));
            } else {
                Promise.resolve().then(() => Promise.resolve().then(resolve));
            }
        });
    }

    // Every action returns an observation with a bumped snapshotId and an empty
    // ref map: the model must read the page again before the next action.
    function finishAction(changed, extra) {
        refs = new Map();
        snapshotId += 1;
        const output = {
            changed: changed === true,
            snapshotId,
            documentId,
            url: String(window.location.href || ""),
            title: collapse(document.title || "", 300),
        };
        if (extra) {
            Object.assign(output, extra);
        }
        return output;
    }

    async function clickElement(params) {
        const { el, ref } = resolveTarget(params);
        const beforeActive = document.activeElement;
        const beforeURL = String(window.location.href || "");
        const beforeValue = typeof el.value === "boolean" || typeof el.value === "string" ? el.value : null;
        const beforeChecked = typeof el.checked === "boolean" ? el.checked : null;
        const beforeText = el.textContent;
        const mutations = observeMutations();
        bringIntoView(el);
        if (!isElementVisible(el, elementRect(el))) {
            mutations.stop();
            throw bridgeError("element_hidden", "The element is not visible.");
        }
        try {
            if (typeof el.click === "function") {
                el.click();
            } else {
                el.dispatchEvent(new MouseEvent("click", { bubbles: true, cancelable: true, view: window }));
            }
            await nextMutationTurn();
        } finally {
            mutations.stop();
        }
        const changed = mutations.didChange()
            || document.activeElement !== beforeActive
            || String(window.location.href || "") !== beforeURL
            || (typeof el.value === "boolean" || typeof el.value === "string" ? el.value : null) !== beforeValue
            || (typeof el.checked === "boolean" ? el.checked : null) !== beforeChecked
            || el.textContent !== beforeText;
        return finishAction(changed, { ref });
    }

    function focusCommand(params) {
        const { el, ref } = resolveTarget(params);
        const before = document.activeElement;
        const focused = focusElement(el, false);
        const changed = focused && before !== el;
        return finishAction(changed, { focused, ref });
    }

    function dispatchInputEvents(el, text) {
        let inputEvent;
        try {
            inputEvent = new InputEvent("input", {
                bubbles: true,
                cancelable: false,
                inputType: "insertText",
                data: text,
            });
        } catch (_) {
            inputEvent = new Event("input", { bubbles: true });
        }
        el.dispatchEvent(inputEvent);
        el.dispatchEvent(new Event("change", { bubbles: true }));
    }

    function setNativeValue(el, prototype, value) {
        let setter = null;
        try {
            const descriptor = Object.getOwnPropertyDescriptor(prototype, "value");
            setter = descriptor && typeof descriptor.set === "function" ? descriptor.set : null;
        } catch (_) {
            setter = null;
        }
        if (setter) {
            setter.call(el, value);
        } else {
            el.value = value;
        }
    }

    function writeToTextField(el, text, replace, prototype) {
        focusElement(el, true);
        const current = typeof el.value === "string" ? el.value : "";
        let next;
        if (replace) {
            next = text;
        } else {
            const start = typeof el.selectionStart === "number" ? el.selectionStart : current.length;
            const end = typeof el.selectionEnd === "number" ? el.selectionEnd : current.length;
            next = current.slice(0, start) + text + current.slice(end);
        }
        setNativeValue(el, prototype, next);
        try {
            el.setSelectionRange(next.length, next.length);
        } catch (_) {
            // Some input types do not support selection ranges.
        }
        dispatchInputEvents(el, text);
    }

    function focusedEditableTarget() {
        const el = document.activeElement;
        if (!el || el === document.body || el === document.documentElement) {
            throw bridgeError("no_focus", "No editable element is focused.");
        }
        const info = describeElement(el);
        if (info.protected || info.secure) {
            throw bridgeError("protected_field", "Protected fields cannot be changed.");
        }
        if (info.disabled) {
            throw bridgeError("element_disabled", "The focused element is disabled.");
        }
        if (!info.visible) {
            throw bridgeError("element_hidden", "The focused element is not visible.");
        }
        return { el, info };
    }

    function typeText(params) {
        if (!params || typeof params.text !== "string") {
            throw bridgeError("bad_params", "text must be a string.");
        }
        const text = params.text;
        const replace = params.replace === true;
        let el;
        let ref;

        if (!params.expected || params.expected.ref === undefined || params.expected.ref === null) {
            expectedIdentity(params, { requireRef: false });
            el = focusedEditableTarget().el;
        } else {
            const target = resolveTarget(params);
            el = target.el;
            ref = target.ref;
        }

        const tag = el.tagName ? el.tagName.toLowerCase() : "";
        if (tag === "input") {
            const type = inputType(el);
            if (type === "password" || isProtectedElement(el, tag, type)) {
                throw bridgeError("protected_field", "Protected fields cannot be changed.");
            }
            if (!TEXT_INPUT_TYPES.has(type)) {
                throw bridgeError("unsupported_element", "This input does not accept text.");
            }
            const before = typeof el.value === "string" ? el.value : "";
            writeToTextField(el, text, replace, window.HTMLInputElement.prototype);
            const changed = (typeof el.value === "string" ? el.value : "") !== before;
            return finishAction(changed, ref === undefined ? {} : { ref });
        }
        if (tag === "textarea") {
            const before = typeof el.value === "string" ? el.value : "";
            writeToTextField(el, text, replace, window.HTMLTextAreaElement.prototype);
            const changed = (typeof el.value === "string" ? el.value : "") !== before;
            return finishAction(changed, ref === undefined ? {} : { ref });
        }
        if (el.isContentEditable) {
            const before = el.textContent || "";
            focusElement(el, true);
            const selection = window.getSelection();
            if (selection) {
                const range = document.createRange();
                range.selectNodeContents(el);
                if (!replace) {
                    range.collapse(false);
                }
                selection.removeAllRanges();
                selection.addRange(range);
            }
            let inserted = false;
            try {
                inserted = document.execCommand("insertText", false, text);
            } catch (_) {
                inserted = false;
            }
            if (!inserted) {
                if (replace) {
                    el.textContent = text;
                } else {
                    el.textContent = (el.textContent || "") + text;
                }
                dispatchInputEvents(el, text);
            }
            const changed = (el.textContent || "") !== before;
            return finishAction(changed, ref === undefined ? {} : { ref });
        }
        throw bridgeError("unsupported_element", "This element does not accept text.");
    }

    function selectOption(params) {
        const { el, ref } = resolveTarget(params);
        if (!el.tagName || el.tagName.toLowerCase() !== "select") {
            throw bridgeError("unsupported_element", "This element is not a select.");
        }
        if (!params || typeof params.option !== "string") {
            throw bridgeError("bad_params", "option must be a string.");
        }
        const wanted = params.option;
        const options = Array.from(el.options || []);
        const labelOf = (option) => collapse(option.label || option.textContent || "", 0);
        const wantedCollapsed = collapse(wanted, 0);
        let chosen = options.find((option) => option.value === wanted);
        if (!chosen) {
            chosen = options.find((option) => labelOf(option) === wantedCollapsed);
        }
        if (!chosen) {
            const lower = wanted.toLowerCase();
            const lowerLabel = wantedCollapsed.toLowerCase();
            chosen = options.find(
                (option) => option.value.toLowerCase() === lower || labelOf(option).toLowerCase() === lowerLabel
            );
        }
        if (!chosen) {
            throw bridgeError("option_not_found", "No option matches.");
        }
        if (chosen.disabled) {
            throw bridgeError("element_disabled", "The option is disabled.");
        }
        const before = typeof el.value === "string" ? el.value : "";
        setNativeValue(el, window.HTMLSelectElement.prototype, chosen.value);
        chosen.selected = true;
        el.dispatchEvent(new Event("input", { bubbles: true }));
        el.dispatchEvent(new Event("change", { bubbles: true }));
        const changed = (typeof el.value === "string" ? el.value : "") !== before;
        return finishAction(changed, { ref });
    }

    function scrollPage(params) {
        expectedIdentity(params, { requireRef: false });
        const dx = params && typeof params.dx === "number" && Number.isFinite(params.dx) ? params.dx : 0;
        const dy = params && typeof params.dy === "number" && Number.isFinite(params.dy) ? params.dy : 0;
        const beforeX = Math.round(window.scrollX || 0);
        const beforeY = Math.round(window.scrollY || 0);
        window.scrollBy(dx, dy);
        const scrollX = Math.round(window.scrollX || 0);
        const scrollY = Math.round(window.scrollY || 0);
        const changed = scrollX !== beforeX || scrollY !== beforeY;
        return finishAction(changed, { scrollX, scrollY });
    }

    function waitResult(status, waitedMs) {
        return {
            status,
            waited_ms: Math.max(0, Math.round(waitedMs)),
            documentId,
            snapshotId,
            url: String(window.location.href || ""),
            title: collapse(document.title || "", 300),
        };
    }

    function waitConditionsMet(params) {
        let hasCondition = false;
        if (typeof params.expect_text === "string" && params.expect_text.length > 0) {
            hasCondition = true;
            if (!actionText().toLowerCase().includes(params.expect_text.toLowerCase())) {
                return { met: false, hasCondition };
            }
        }
        if (typeof params.gone_text === "string" && params.gone_text.length > 0) {
            hasCondition = true;
            if (actionText().toLowerCase().includes(params.gone_text.toLowerCase())) {
                return { met: false, hasCondition };
            }
        }
        if (typeof params.expect_url_contains === "string" && params.expect_url_contains.length > 0) {
            hasCondition = true;
            if (!String(window.location.href || "").includes(params.expect_url_contains)) {
                return { met: false, hasCondition };
            }
        }
        return { met: true, hasCondition };
    }

    // Bounded in-page wait. Used by background.js for browser_wait; resolves
    // satisfied, timed_out or page_changed. Reloads unload this script, which
    // background.js observes as a closed message port.
    function waitCommand(params) {
        return new Promise((resolve) => {
            const expected = params && params.expected && typeof params.expected === "object" ? params.expected : null;
            if (expected && typeof expected.documentId === "string" && expected.documentId !== documentId) {
                resolve(waitResult("page_changed", 0));
                return;
            }
            const stableMs = typeof params.stable_ms === "number" && Number.isFinite(params.stable_ms)
                ? Math.max(0, Math.min(10000, Math.round(params.stable_ms)))
                : 0;
            const chunkTimeout = typeof params.timeout_ms === "number" && Number.isFinite(params.timeout_ms)
                ? Math.max(50, Math.min(10000, Math.round(params.timeout_ms)))
                : 500;
            const started = Date.now();
            let finished = false;
            let timer = null;
            let observer = null;
            let satisfiedSince = null;
            let stableSignature = null;
            let stableSince = null;

            function cleanup() {
                if (timer !== null) {
                    clearTimeout(timer);
                    timer = null;
                }
                if (observer) {
                    observer.disconnect();
                    observer = null;
                }
            }

            function finish(status) {
                if (finished) {
                    return;
                }
                finished = true;
                cleanup();
                resolve(waitResult(status, Date.now() - started));
            }

            function pageSignature() {
                return String(window.location.href || "") + "\n" + actionText();
            }

            function check() {
                if (finished) {
                    return;
                }
                const now = Date.now();
                const { met, hasCondition } = waitConditionsMet(params || {});
                if (hasCondition) {
                    if (met) {
                        if (stableMs <= 0) {
                            finish("satisfied");
                            return;
                        }
                        if (satisfiedSince === null) {
                            satisfiedSince = now;
                        }
                        if (now - satisfiedSince >= stableMs) {
                            finish("satisfied");
                            return;
                        }
                    } else {
                        satisfiedSince = null;
                    }
                } else if (stableMs > 0) {
                    const signature = pageSignature();
                    if (stableSignature === null || signature !== stableSignature) {
                        stableSignature = signature;
                        stableSince = now;
                    }
                    if (stableSince !== null && now - stableSince >= stableMs) {
                        finish("satisfied");
                        return;
                    }
                } else {
                    finish("satisfied");
                    return;
                }
                const elapsed = now - started;
                if (elapsed >= chunkTimeout) {
                    finish("timed_out");
                    return;
                }
                timer = setTimeout(check, Math.min(WAIT_POLL_MS, Math.max(10, chunkTimeout - elapsed)));
            }

            if (typeof MutationObserver === "function" && document.documentElement) {
                try {
                    observer = new MutationObserver(() => {});
                    observer.observe(document.documentElement, {
                        subtree: true,
                        childList: true,
                        attributes: true,
                        characterData: true,
                    });
                } catch (_) {
                    observer = null;
                }
            }
            check();
        });
    }

    function statusCommand() {
        return {
            documentId,
            snapshotId,
            url: String(window.location.href || ""),
            title: collapse(document.title || "", 300),
        };
    }

    function handle(method, params) {
        switch (method) {
            case "snapshot":
                return takeSnapshot();
            case "click":
                return clickElement(params);
            case "focus":
                return focusCommand(params);
            case "type":
                return typeText(params);
            case "select":
                return selectOption(params);
            case "scroll":
                return scrollPage(params);
            case "wait":
                return waitCommand(params);
            case "status":
                return statusCommand();
            default:
                throw bridgeError("unsupported_method", "Unknown command.");
        }
    }

    function sendFailure(sendResponse, error) {
        if (error && typeof error.bridgeCode === "string") {
            sendResponse({
                ok: false,
                error: {
                    code: error.bridgeCode,
                    message: String(error.message || "The command failed."),
                },
            });
        } else {
            sendResponse({
                ok: false,
                error: { code: "internal_error", message: "The command failed." },
            });
        }
    }

    chrome.runtime.onMessage.addListener((message, _sender, sendResponse) => {
        if (!message || typeof message !== "object" || typeof message.method !== "string") {
            return false;
        }
        try {
            const params = message.params && typeof message.params === "object" ? message.params : {};
            const result = handle(message.method, params);
            if (result && typeof result.then === "function") {
                result.then(
                    (value) => sendResponse({ ok: true, result: value }),
                    (error) => sendFailure(sendResponse, error)
                );
                return true;
            }
            sendResponse({ ok: true, result });
        } catch (error) {
            sendFailure(sendResponse, error);
        }
        return false;
    });
})();
