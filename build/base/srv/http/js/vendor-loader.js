/**
 * Offline-first vendor script loader with a sessionStorage-backed CDN fallback.
 * Single source of truth for UIkit, HLS.js, and MPEGTS.js asset URLs.
 */
(() => {
	'use strict';

	const THEME_STORAGE_KEY = 'theme';
	const FALLBACK_STORAGE_KEY = 'vdr_vendor_cdn_until';
	const FALLBACK_TTL_MS = 5 * 60 * 1000;

	/**
	 * Reads the persisted theme preference from localStorage.
	 * @returns {string|null}
	 */
	const getSavedTheme = () => {
		try {
			const saved = localStorage.getItem(THEME_STORAGE_KEY);
			return saved === 'dark' || saved === 'light' ? saved : null;
		} catch {
			// Ignore restricted storage contexts.
			return null;
		}
	};

	/**
	 * Applies the active theme to root attributes, stylesheets, and meta tags.
	 * @param {string} theme - 'light' or 'dark'.
	 * @param {boolean} [save=false] - Whether to persist the choice in localStorage.
	 */
	const applyTheme = (theme, save = false) => {
		document.documentElement.setAttribute('data-theme', theme);

		const lightLink = document.getElementById('theme-light');
		const darkLink = document.getElementById('theme-dark');
		if (lightLink && darkLink) {
			lightLink.disabled = (theme === 'dark');
			darkLink.disabled = (theme === 'light');
		}

		const colorSchemeMeta = document.querySelector('meta[name="color-scheme"]');
		if (colorSchemeMeta) {
			colorSchemeMeta.setAttribute('content', theme);
		}

		if (save) {
			try {
				localStorage.setItem(THEME_STORAGE_KEY, theme);
			} catch {
				// Ignore restricted storage contexts.
			}
		}
	};

	// Prevent FOUC synchronously in <head> right after #theme-light and #theme-dark.
	const initialTheme = getSavedTheme()
		|| (window.matchMedia('(prefers-color-scheme: dark)').matches ? 'dark' : 'light');
	applyTheme(initialTheme, false);

	const VENDOR_LIBS = Object.freeze({
		uikit: {
			local: '/js/uikit.min.js',
			cdn: 'https://cdn.jsdelivr.net/npm/uikit@latest/dist/js/uikit.min.js'
		},
		'uikit-icons': {
			local: '/js/uikit-icons.min.js',
			cdn: 'https://cdn.jsdelivr.net/npm/uikit@latest/dist/js/uikit-icons.min.js'
		},
		hls: {
			local: '/js/hls.min.js',
			cdn: 'https://cdn.jsdelivr.net/npm/hls.js@latest/dist/hls.min.js'
		},
		mpegts: {
			local: '/js/mpegts.min.js',
			cdn: 'https://cdn.jsdelivr.net/npm/mpegts.js@latest/dist/mpegts.min.js'
		}
	});

	/** @type {Map<string, Promise<void>>} */
	const loadedScripts = new Map();
	/** @type {Map<string, Promise<void>>} */
	const pendingLibs = new Map();

	/**
	 * Checks whether recent local asset failures require direct CDN fallback.
	 * @returns {boolean}
	 */
	const useCdnDirectly = () => {
		try {
			const until = Number(sessionStorage.getItem(FALLBACK_STORAGE_KEY) || '0');
			if (until > Date.now()) return true;
			if (until) sessionStorage.removeItem(FALLBACK_STORAGE_KEY);
		} catch {
			// Ignore restricted storage contexts.
		}
		return false;
	};

	/**
	 * Remembers CDN fallback preference for the current tab for FALLBACK_TTL_MS.
	 */
	const rememberCdnFallback = () => {
		try {
			sessionStorage.setItem(FALLBACK_STORAGE_KEY, String(Date.now() + FALLBACK_TTL_MS));
		} catch {
			// Ignore restricted storage contexts.
		}
	};

	/**
	 * Injects a single script URL once and resolves when loaded.
	 * @param {string} src
	 * @returns {Promise<void>}
	 */
	const appendScript = (src) => {
		if (loadedScripts.has(src)) return loadedScripts.get(src);

		const promise = new Promise((resolve, reject) => {
			const script = document.createElement('script');
			script.src = src;
			script.async = false;
			script.onload = () => resolve();
			script.onerror = () => {
				loadedScripts.delete(src);
				script.remove();
				reject(new Error(`Failed to load ${src}`));
			};
			document.head.appendChild(script);
		});

		loadedScripts.set(src, promise);
		return promise;
	};

	/**
	 * Loads a named vendor library locally first, falling back to jsDelivr @latest.
	 * @param {keyof typeof VENDOR_LIBS} name
	 * @returns {Promise<void>}
	 */
	const loadVendorScript = (name) => {
		if (pendingLibs.has(name)) return pendingLibs.get(name);

		const entry = VENDOR_LIBS[name];
		if (!entry) {
			return Promise.reject(new Error(`Unknown vendor library: ${name}`));
		}

		const promise = (async () => {
			if (useCdnDirectly()) {
				try {
					await appendScript(entry.cdn);
					return;
				} catch {
					await appendScript(entry.local);
					return;
				}
			}

			try {
				await appendScript(entry.local);
			} catch {
				rememberCdnFallback();
				await appendScript(entry.cdn);
			}
		})();

		pendingLibs.set(name, promise);
		promise.catch(() => pendingLibs.delete(name));
		return promise;
	};

	/**
	 * Runs callback on DOMContentLoaded, or immediately if the DOM is already ready.
	 * @param {() => void} fn
	 */
	window.onAppReady = (fn) => {
		if (document.readyState === 'loading') {
			document.addEventListener('DOMContentLoaded', fn, { once: true });
		} else {
			fn();
		}
	};

	window.getSavedTheme = getSavedTheme;
	window.applyTheme = applyTheme;
	window.loadVendorScript = loadVendorScript;

	// Capture optional page-specific scripts before asynchronous loading starts.
	const currentScript = document.currentScript;
	const extraScripts = (currentScript?.dataset.scripts || '')
		.split(',')
		.map((s) => s.trim())
		.filter(Boolean);

	(async () => {
		await loadVendorScript('uikit');
		await loadVendorScript('uikit-icons');
		await appendScript('/js/uikit-extension.js');
		await appendScript('/js/additions.js');
		for (const src of extraScripts) {
			await appendScript(src);
		}
	})().catch((err) => {
		console.error('[vendor-loader] Failed to initialize UI scripts:', err);
	});
})();


// vim: ts=4 sw=4 noet:
// kate: space-indent off; indent-width 4; mixed-indent off;
