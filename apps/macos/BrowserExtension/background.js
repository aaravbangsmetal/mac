/*
 * Mac Browser Bridge - MV3 service worker.
 *
 * Opens a native messaging port to the Mac app host, forwards command
 * requests to the active tab's content script, and sends each response back
 * as one JSON object. Chrome adds the 4-byte length prefix on the native
 * messaging wire; port.postMessage carries exactly one message.
 */
"use strict";

const HOST_NAME = "io.github.aaravbangsmetal.mac.bridge";
const RECONNECT_BASE_MS = 500;
const RECONNECT_MAX_MS = 30000;
const ALLOWED_METHODS = new Set(["snapshot", "click", "focus", "type", "select", "scroll"]);
const SCRIPTABLE_URL = /^(https?|file):/i;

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

async function sendToTab(tabId, payload, allowInject) {
    try {
        const response = await chrome.tabs.sendMessage(tabId, payload, { frameId: 0 });
        if (response === undefined || response === null) {
            throw new Error("no_response");
        }
        return response;
    } catch (error) {
        if (allowInject && isMissingReceiver(error)) {
            try {
                await chrome.scripting.executeScript({
                    target: { tabId, frameIds: [0] },
                    files: ["content.js"],
                });
            } catch (_) {
                throw contentUnavailable();
            }
            return sendToTab(tabId, payload, false);
        }
        throw contentUnavailable();
    }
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

async function dispatch(message) {
    const method = message.method;
    if (method === "status") {
        const manifest = chrome.runtime.getManifest();
        let tabId = null;
        try {
            const tab = await activeTab();
            tabId = tab.id;
        } catch (_) {
            tabId = null;
        }
        return {
            connected: true,
            host: HOST_NAME,
            version: manifest.version,
            hasActiveTab: tabId !== null,
        };
    }
    if (typeof method !== "string" || !ALLOWED_METHODS.has(method)) {
        throw bridgeError("unsupported_method", "Unknown command.");
    }
    const tab = await activeTab();
    const url = typeof tab.url === "string" ? tab.url : "";
    if (url && !SCRIPTABLE_URL.test(url)) {
        throw bridgeError("unsupported_page", "This page does not allow extension scripts.");
    }
    const params = message.params && typeof message.params === "object" && !Array.isArray(message.params)
        ? message.params
        : {};
    let response;
    try {
        response = await sendToTab(tab.id, { method, params }, true);
    } catch (error) {
        throw error && error.bridgeCode ? error : contentUnavailable();
    }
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
