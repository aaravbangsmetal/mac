/*
 * Mac Browser Bridge - MV3 service worker.
 *
 * Opens a native messaging port to the Mac app host, forwards command
 * requests to the active tab's content script, and sends each response back
 * as one JSON object. Chrome adds the 4-byte length prefix on the native
 * messaging wire; port.postMessage carries exactly one message.
 *
 * Every action is checked against the tab identity the snapshot was taken on:
 * a different active tab is page_changed before the content script is reached.
 */
"use strict";

const HOST_NAME = "io.github.aaravbangsmetal.mac.bridge";
const RECONNECT_BASE_MS = 500;
const RECONNECT_MAX_MS = 30000;
const ACTION_METHODS = new Set(["click", "focus", "type", "select", "scroll"]);
const SCRIPTABLE_URL = /^(https?|file):/i;
const WAIT_DEFAULT_MS = 5000;
const WAIT_MIN_MS = 100;
const WAIT_MAX_MS = 10000;

let port = null;
let reconnectDelay = RECONNECT_BASE_MS;
let reconnectTimer = null;

function bridgeError(code, message) {
    return { bridgeCode: code, message };
}

function normalizeError(error) {
    if (error && typeof error.bridgeCode === "string") {
        return { code: error.bridgeCode, message: String(error.message || "The request failed.") };
    }
    return { code: "bridge_error", message: "The browser bridge could not complete the request." };
}

function clearReconnectTimer() {
    if (reconnectTimer !== null) {
        clearTimeout(reconnectTimer);
        reconnectTimer = null;
    }
}

function scheduleReconnect() {
    if (reconnectTimer !== null) {
        return;
    }
    const delay = reconnectDelay;
    reconnectDelay = Math.min(reconnectDelay * 2, RECONNECT_MAX_MS);
    reconnectTimer = setTimeout(() => {
        reconnectTimer = null;
        connect();
    }, delay);
}

function connect() {
    if (port !== null) {
        return;
    }
    clearReconnectTimer();
    let nextPort;
    try {
        nextPort = chrome.runtime.connectNative(HOST_NAME);
    } catch (_) {
        nextPort = null;
    }
    if (!nextPort) {
        scheduleReconnect();
        return;
    }
    port = nextPort;
    nextPort.onMessage.addListener((message) => {
        reconnectDelay = RECONNECT_BASE_MS;
        handleHostMessage(nextPort, message);
    });
    nextPort.onDisconnect.addListener(() => {
        if (port === nextPort) {
            port = null;
        }
        scheduleReconnect();
    });
}

function postToHost(activePort, message) {
    if (port !== activePort) {
        return;
    }
    try {
        activePort.postMessage(message);
    } catch (_) {
        // The port closed between the request and the response; onDisconnect
        // schedules the reconnect.
    }
}

function contentUnavailable() {
    return bridgeError("content_unavailable", "The page did not respond. Reload the tab and try again.");
}

function isMissingReceiver(error) {
    if (!error) {
        return false;
    }
    const text = String(error.message || error);
    return (
        text.includes("Receiving end does not exist") ||
        text.includes("Could not establish connection") ||
        text === "no_response"
    );
}

async function sendRaw(tabId, payload) {
    const response = await chrome.tabs.sendMessage(tabId, payload, { frameId: 0 });
    if (response === undefined || response === null) {
        throw new Error("no_response");
    }
    return response;
}

async function injectContent(tabId) {
    await chrome.scripting.executeScript({
        target: { tabId, frameIds: [0] },
        files: ["content.js"],
    });
}

async function sendToTab(tabId, payload, allowInject) {
    try {
        return await sendRaw(tabId, payload);
    } catch (error) {
        if (allowInject && isMissingReceiver(error)) {
            try {
                await injectContent(tabId);
            } catch (_) {
                throw contentUnavailable();
            }
            try {
                return await sendRaw(tabId, payload);
            } catch (_) {
                throw contentUnavailable();
            }
        }
        throw contentUnavailable();
    }
}

function unwrapContentResponse(response) {
    if (response && response.ok === true) {
        return response.result === undefined ? {} : response.result;
    }
    if (response && response.ok === false && response.error && typeof response.error === "object") {
        const code = typeof response.error.code === "string" ? response.error.code : "request_failed";
        const detail = typeof response.error.message === "string"
            ? response.error.message
            : "The request failed.";
        throw bridgeError(code, detail);
    }
    throw contentUnavailable();
}

async function activeTab() {
    let tabs;
    try {
        tabs = await chrome.tabs.query({ active: true, lastFocusedWindow: true });
    } catch (_) {
        tabs = [];
    }
    const tab = Array.isArray(tabs) && tabs.length > 0 ? tabs[0] : null;
    if (!tab || typeof tab.id !== "number") {
        throw bridgeError("no_active_tab", "No active browser tab.");
    }
    return tab;
}

function validateExpected(params) {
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
    if (expected.ref !== undefined && expected.ref !== null) {
        if (typeof expected.ref !== "number" || !Number.isInteger(expected.ref) || expected.ref < 1) {
            throw bridgeError("bad_params", "expected.ref must be a positive integer.");
        }
    }
    return expected;
}

async function snapshotOnTab(tab) {
    const response = await sendToTab(tab.id, { method: "snapshot", params: {} }, true);
    const result = unwrapContentResponse(response);
    if (!result || typeof result !== "object" || Array.isArray(result)) {
        throw contentUnavailable();
    }
    return Object.assign({}, result, { tabId: tab.id });
}

async function actionOnTab(tab, method, params) {
    const expected = validateExpected(params);
    if (expected.tabId !== tab.id) {
        throw bridgeError("page_changed", "The active tab changed. Take a fresh snapshot.");
    }
    const beforeURL = typeof tab.url === "string" ? tab.url : "";
    let response;
    try {
        response = await sendToTab(tab.id, { method, params }, true);
    } catch (error) {
        // A click can start a navigation before the content script replies.
        // Report page_changed so the caller takes a fresh snapshot.
        if (error && error.bridgeCode === "content_unavailable") {
            let after = null;
            try {
                after = await chrome.tabs.get(tab.id);
            } catch (_) {
                after = null;
            }
            const urlChanged = after && typeof after.url === "string" && after.url && after.url !== beforeURL;
            if (urlChanged || (after && after.status === "loading")) {
                throw bridgeError("page_changed", "The page changed. Take a fresh snapshot.");
            }
        }
        throw error;
    }
    const result = unwrapContentResponse(response);
    if (!result || typeof result !== "object" || Array.isArray(result)) {
        throw contentUnavailable();
    }
    const output = Object.assign({}, result, { tabId: tab.id });
    let after = null;
    try {
        after = await chrome.tabs.get(tab.id);
    } catch (_) {
        after = null;
    }
    if (after && typeof after.url === "string" && after.url && after.url !== beforeURL) {
        output.navigated = true;
        output.url = after.url;
        if (typeof after.title === "string" && after.title) {
            output.title = after.title;
        }
    }
    return output;
}

function clampWaitTimeout(value) {
    if (typeof value !== "number" || !Number.isFinite(value)) {
        return WAIT_DEFAULT_MS;
    }
    return Math.max(WAIT_MIN_MS, Math.min(WAIT_MAX_MS, Math.round(value)));
}

async function sendWaitToTab(tabId, payload) {
    try {
        return await sendRaw(tabId, payload);
    } catch (error) {
        if (!isMissingReceiver(error)) {
            return null;
        }
        try {
            await injectContent(tabId);
        } catch (_) {
            return null;
        }
        try {
            return await sendRaw(tabId, payload);
        } catch (_) {
            return null;
        }
    }
}

async function pageChangedFallback(tab, started, timeoutMs) {
    const waited = Math.max(0, Math.min(timeoutMs, Date.now() - started));
    let tabNow = tab;
    try {
        tabNow = await chrome.tabs.get(tab.id);
    } catch (_) {
        tabNow = tab;
    }
    let result = {
        status: "page_changed",
        waited_ms: waited,
        tabId: tab.id,
        url: typeof tabNow.url === "string" ? tabNow.url : "",
    };
    if (typeof tabNow.title === "string" && tabNow.title) {
        result.title = tabNow.title;
    }
    try {
        const pong = await sendRaw(tab.id, { method: "status", params: {} });
        if (pong && pong.ok === true && pong.result && typeof pong.result === "object") {
            if (typeof pong.result.documentId === "string") {
                result.documentId = pong.result.documentId;
            }
            if (typeof pong.result.snapshotId === "number") {
                result.snapshotId = pong.result.snapshotId;
            }
            if (typeof pong.result.url === "string") {
                result.url = pong.result.url;
            }
            if (typeof pong.result.title === "string") {
                result.title = pong.result.title;
            }
        }
    } catch (_) {
        // The replacement page may still be loading; page_changed stands.
    }
    return result;
}

async function waitOnTab(tab, params) {
    const started = Date.now();
    const timeoutMs = clampWaitTimeout(params.timeout_ms);
    const expected = params.expected && typeof params.expected === "object" && !Array.isArray(params.expected)
        ? params.expected
        : null;
    if (expected && typeof expected.tabId === "number" && expected.tabId !== tab.id) {
        return { status: "page_changed", waited_ms: 0, tabId: tab.id };
    }
    const expectedDoc = expected && typeof expected.documentId === "string" ? expected.documentId : null;
    const payload = {
        method: "wait",
        params: {
            timeout_ms: timeoutMs,
            expect_text: params.expect_text,
            gone_text: params.gone_text,
            expect_url_contains: params.expect_url_contains,
            stable_ms: params.stable_ms,
            expected: expectedDoc ? { documentId: expectedDoc } : undefined,
        },
    };
    const response = await sendWaitToTab(tab.id, payload);
    if (response && response.ok === true && response.result && typeof response.result === "object") {
        const result = Object.assign({}, response.result, { tabId: tab.id });
        if (typeof result.status !== "string") {
            result.status = "timed_out";
        }
        return result;
    }
    if (response && response.ok === false) {
        const error = normalizeError(response.error && typeof response.error === "object" ? {
            bridgeCode: response.error.code,
            message: response.error.message,
        } : null);
        throw bridgeError(error.code, error.message);
    }
    return pageChangedFallback(tab, started, timeoutMs);
}

async function statusResult() {
    const manifest = chrome.runtime.getManifest();
    let tab = null;
    try {
        tab = await activeTab();
    } catch (_) {
        tab = null;
    }
    const result = {
        connected: true,
        host: HOST_NAME,
        version: manifest.version,
        hasActiveTab: tab !== null,
        activePage: false,
    };
    if (tab === null) {
        return result;
    }
    result.activeTab = { tabId: tab.id };
    if (typeof tab.windowId === "number") {
        result.activeTab.windowId = tab.windowId;
        try {
            const win = await chrome.windows.get(tab.windowId);
            if (win && typeof win.focused === "boolean") {
                result.windowFocused = win.focused;
            }
        } catch (_) {
            // Window focus is optional diagnostics; the tab id still stands.
        }
    }
    if (typeof tab.url === "string" && tab.url) {
        result.activeTab.url = tab.url;
    }
    if (typeof tab.title === "string" && tab.title) {
        result.activeTab.title = tab.title;
    }
    const url = typeof tab.url === "string" ? tab.url : "";
    if (!url || !SCRIPTABLE_URL.test(url)) {
        return result;
    }
    try {
        const response = await sendToTab(tab.id, { method: "status", params: {} }, false);
        const page = unwrapContentResponse(response);
        if (page && typeof page === "object" && !Array.isArray(page)) {
            result.activePage = true;
            if (typeof page.documentId === "string") {
                result.documentId = page.documentId;
            }
            if (typeof page.snapshotId === "number") {
                result.snapshotId = page.snapshotId;
            }
            if (typeof page.url === "string" && !result.activeTab.url) {
                result.activeTab.url = page.url;
            }
            if (typeof page.title === "string" && !result.activeTab.title) {
                result.activeTab.title = page.title;
            }
        }
    } catch (_) {
        result.activePage = false;
    }
    return result;
}

async function dispatch(message) {
    const method = message.method;
    if (method === "status") {
        return statusResult();
    }
    if (typeof method !== "string") {
        throw bridgeError("unsupported_method", "Unknown command.");
    }
    const tab = await activeTab();
    if (method === "snapshot") {
        const url = typeof tab.url === "string" ? tab.url : "";
        if (url && !SCRIPTABLE_URL.test(url)) {
            throw bridgeError("unsupported_page", "This page does not allow extension scripts.");
        }
        return snapshotOnTab(tab);
    }
    if (!ACTION_METHODS.has(method) && method !== "wait") {
        throw bridgeError("unsupported_method", "Unknown command.");
    }
    const url = typeof tab.url === "string" ? tab.url : "";
    if (url && !SCRIPTABLE_URL.test(url)) {
        throw bridgeError("unsupported_page", "This page does not allow extension scripts.");
    }
    const params = message.params && typeof message.params === "object" && !Array.isArray(message.params)
        ? message.params
        : {};
    if (method === "wait") {
        return waitOnTab(tab, params);
    }
    return actionOnTab(tab, method, params);
}

async function handleHostMessage(activePort, message) {
    if (!message || typeof message !== "object") {
        return;
    }
    const id = typeof message.id === "number" ? message.id : 0;
    try {
        const result = await dispatch(message);
        postToHost(activePort, { id, ok: true, result });
    } catch (error) {
        postToHost(activePort, { id, ok: false, error: normalizeError(error) });
    }
}

chrome.runtime.onInstalled.addListener(() => {
    connect();
});

chrome.runtime.onStartup.addListener(() => {
    connect();
});

connect();
