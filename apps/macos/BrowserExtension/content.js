/*
 * Mac Browser Bridge - content script (top-level document only).
 *
 * Runs in an isolated world. It reads a compact DOM snapshot and performs a
 * few bounded actions on elements referenced by the most recent snapshot.
 * Page text is data, never code: nothing here evaluates strings as script.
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
    const SKIP_ANCESTORS = "script,style,noscript,template";

    // Elements addressed by the most recent snapshot. A new snapshot replaces
    // the map, so refs from an older snapshot are rejected as unknown.
    let refs = new Map();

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

    function valueFor(el, tag, type) {
        if (tag === "input") {
            if (type === "password") {
                return { value: undefined, secure: true };
            }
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
            let type;
            if (tag === "input") {
                type = inputType(el);
                if (type === "hidden") {
                    continue;
                }
            } else if (tag === "button") {
                const raw = (el.getAttribute("type") || "submit").trim().toLowerCase();
                type = raw || "submit";
            }

            const rect = elementRect(el);
            const visible = isElementVisible(el, rect);
            const role = elementRole(el, tag, type || "");
            const name = accessibleName(el, tag, type || "");
            const { value, secure } = valueFor(el, tag, type || "");

            nextRef += 1;
            const entry = {
                ref: nextRef,
                role,
                name,
                rect,
                visible,
                disabled: isElementDisabled(el),
                tag,
            };
            if (value !== undefined) {
                entry.value = value;
            }
            if (type !== undefined) {
                entry.type = type;
            }
            if (secure === true) {
                entry.secure = true;
            }
            elements.push(entry);
            nextRefs.set(nextRef, el);
        }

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

    function resolveRef(params, options) {
        const settings = options || {};
        const ref = params ? params.ref : undefined;
        if (typeof ref !== "number" || !Number.isInteger(ref) || ref < 1) {
            throw bridgeError("bad_params", "A numeric ref from the latest snapshot is required.");
        }
        const el = refs.get(ref);
        if (!el) {
            throw bridgeError("unknown_ref", "Unknown element ref. Take a new snapshot first.");
        }
        if (!el.isConnected) {
            throw bridgeError("stale_ref", "The element is no longer on the page. Take a new snapshot.");
        }
        if (settings.rejectDisabled && isElementDisabled(el)) {
            throw bridgeError("element_disabled", "The element is disabled.");
        }
        if (!isElementVisible(el, elementRect(el))) {
            throw bridgeError("element_not_visible", "The element is not visible.");
        }
        return el;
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

    function clickElement(params) {
        const ref = params ? params.ref : undefined;
        const el = resolveRef(params, { rejectDisabled: true });
        bringIntoView(el);
        if (!isElementVisible(el, elementRect(el))) {
            throw bridgeError("element_not_visible", "The element is not visible.");
        }
        if (typeof el.click === "function") {
            el.click();
        } else {
            el.dispatchEvent(new MouseEvent("click", { bubbles: true, cancelable: true, view: window }));
        }
        return { clicked: true, ref };
    }

    function focusCommand(params) {
        const ref = params ? params.ref : undefined;
        const el = resolveRef(params, { rejectDisabled: true });
        const focused = focusElement(el, false);
        return { focused, ref };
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

    function typeText(params) {
        if (!params || typeof params.text !== "string") {
            throw bridgeError("bad_params", "text must be a string.");
        }
        const text = params.text;
        const replace = params.replace === true;
        let el;

        if (params.ref === undefined || params.ref === null) {
            el = document.activeElement;
            if (!el || el === document.body || el === document.documentElement) {
                throw bridgeError("no_focus", "No editable element is focused.");
            }
            if (!isElementVisible(el, elementRect(el))) {
                throw bridgeError("element_not_visible", "The focused element is not visible.");
            }
            if (isElementDisabled(el)) {
                throw bridgeError("element_disabled", "The focused element is disabled.");
            }
        } else {
            el = resolveRef(params, { rejectDisabled: true });
        }

        const tag = el.tagName ? el.tagName.toLowerCase() : "";
        if (tag === "input") {
            const type = inputType(el);
            if (type === "password") {
                throw bridgeError("secure_field", "Password fields are never typed into.");
            }
            if (!TEXT_INPUT_TYPES.has(type)) {
                throw bridgeError("unsupported_element", "This input does not accept text.");
            }
            writeToTextField(el, text, replace, window.HTMLInputElement.prototype);
            return { typed: true };
        }
        if (tag === "textarea") {
            writeToTextField(el, text, replace, window.HTMLTextAreaElement.prototype);
            return { typed: true };
        }
        if (el.isContentEditable) {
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
            return { typed: true };
        }
        throw bridgeError("unsupported_element", "This element does not accept text.");
    }

    function selectOption(params) {
        const el = resolveRef(params, { rejectDisabled: true });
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
        setNativeValue(el, window.HTMLSelectElement.prototype, chosen.value);
        chosen.selected = true;
        el.dispatchEvent(new Event("input", { bubbles: true }));
        el.dispatchEvent(new Event("change", { bubbles: true }));
        return { selected: true };
    }

    function scrollPage(params) {
        const dx = params && typeof params.dx === "number" && Number.isFinite(params.dx) ? params.dx : 0;
        const dy = params && typeof params.dy === "number" && Number.isFinite(params.dy) ? params.dy : 0;
        window.scrollBy(dx, dy);
        return {
            scrollX: Math.round(window.scrollX || 0),
            scrollY: Math.round(window.scrollY || 0),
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
            default:
                throw bridgeError("unsupported_method", "Unknown command.");
        }
    }

    chrome.runtime.onMessage.addListener((message, _sender, sendResponse) => {
        if (!message || typeof message !== "object" || typeof message.method !== "string") {
            return false;
        }
        try {
            const params = message.params && typeof message.params === "object" ? message.params : {};
            const result = handle(message.method, params);
            sendResponse({ ok: true, result });
        } catch (error) {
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
        return false;
    });
})();
