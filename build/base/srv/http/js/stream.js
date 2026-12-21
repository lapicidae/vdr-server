/**
 * VDR-Server Docker Web Interface
 * High-level application logic for streaming, UI interactions, and host management.
 * @requires UIkit 3.x (https://getuikit.com/)
 * @requires mpegts.js / hls.js (loaded on demand via vendor-loader.js)
 */

// --- 1. Constants & Configuration ---

/** @const {string} Path to the streamdev CGI proxy */
const PROXY_PATH = '/cgi-bin/streamdev_proxy.cgi';

/** @type {boolean} Global toggle for console debug logging */
const DEBUG_MODE = false;

/** @type {boolean} If true, prefers native WebKit HLS over Hls.js when available */
const FORCE_NATIVE_HLS = false;

/**
 * Centralized debug logger.
 * @param {string} message - The message to log.
 * @param {string} [level='log'] - Console method to use (log, debug, info, warn, error).
 */
const debugLog = (message, level = 'log') => {
	if (!DEBUG_MODE) return;
	console[level](message);
};

/**
 * @typedef {'idle'|'stopping'|'loading'|'playing'|'error'} PlayerStateValue
 * @enum {PlayerStateValue}
 */
const PlayerState = Object.freeze({
	IDLE: 'idle',
	STOPPING: 'stopping',
	LOADING: 'loading',
	PLAYING: 'playing',
	ERROR: 'error'
});

/** @type {Object<string, string>} Centralized UI text strings */
const UI_TEXT = Object.freeze({
	DEFAULT_TITLE: 'Live TV Player',
	STOPPED: 'Playback stopped.',
	CONNECTING: 'Connecting to ',
	PLAYING: 'Playing: ',
	RELOADING: 'Reloading playlist...',
	LOADING: 'Loading playlist...',
	READY: ' channels loaded and ready.',
	CHOOSE_CHANNEL: '-- Choose Channel --',
	PAUSED: 'Paused: ',
	NOT_FOUND: 'not found in new playlist.',
	ERR_STARTUP: 'Startup error.',
	ERR_LOAD: 'Load Error: ',
	ERR_EMPTY: 'Server returned empty data.',
	DEINTERLACE_UNAVAILABLE: 'Not available with this quality',
	MUTED: 'Muted'
});

/**
 * Allowed state transitions for the player state machine.
 * @const {Record<PlayerStateValue, PlayerStateValue[]>}
 */
const VALID_PLAYER_STATE_TRANSITIONS = Object.freeze({
	[PlayerState.IDLE]: [PlayerState.LOADING],
	[PlayerState.LOADING]: [PlayerState.PLAYING, PlayerState.ERROR, PlayerState.IDLE, PlayerState.STOPPING, PlayerState.LOADING],
	[PlayerState.PLAYING]: [PlayerState.STOPPING, PlayerState.ERROR, PlayerState.LOADING],
	[PlayerState.ERROR]: [PlayerState.LOADING, PlayerState.IDLE, PlayerState.STOPPING],
	[PlayerState.STOPPING]: [PlayerState.IDLE, PlayerState.ERROR, PlayerState.LOADING]
});

/** @const {Set<string>} */
const IGNORE_PLAYER_ERRORS_WHILE = new Set([PlayerState.STOPPING, PlayerState.LOADING]);

/** @const {Object<string, string>} Mapping for alert types to CSS classes */
const STATUS_CLASSES = Object.freeze({
	info: 'uk-alert-primary',
	success: 'uk-alert-success',
	warning: 'uk-alert-warning',
	error: 'uk-alert-danger'
});

/**
 * Reads a value from localStorage safely.
 * @param {string} key
 * @returns {string|null}
 */
const readStorage = (key) => {
	try {
		return localStorage.getItem(key);
	} catch {
		return null;
	}
};

/**
 * Writes a value to localStorage safely.
 * @param {string} key
 * @param {string|number|boolean} value
 */
const writeStorage = (key, value) => {
	try {
		localStorage.setItem(key, String(value));
	} catch {
		// Ignore restricted storage contexts.
	}
};

/**
 * Main application entry point on app ready.
 */
(window.onAppReady || ((fn) => document.addEventListener('DOMContentLoaded', fn)))(async () => {

	// --- 2. DOM Element References ---

	/** @type {HTMLSelectElement|null} */
	const channelSelect = document.getElementById('channelSelect');
	/** @type {HTMLSelectElement|null} */
	const streamTypeSelect = document.getElementById('streamTypeSelect');
	/** @type {HTMLSelectElement|null} */
	const qualitySelect = document.getElementById('qualitySelect');
	/** @type {HTMLInputElement|null} */
	const deinterlaceCheck = document.getElementById('deinterlaceCheck');
	/** @type {HTMLElement|null} */
	const deinterlaceContainer = document.getElementById('deinterlaceContainer');
	/** @type {HTMLElement|null} */
	const statusInfo = document.getElementById('statusInfo');
	/** @type {HTMLElement|null} */
	const stationName = document.getElementById('station-name');
	/** @type {HTMLVideoElement|null} */
	const videoElement = document.getElementById('videoElement');
	/** @type {HTMLImageElement|null} */
	const currentChannelLogo = document.getElementById('currentChannelLogo');
	/** @type {HTMLImageElement|null} */
	const playerPlaceholderLogo = document.getElementById('playerPlaceholderLogo');
	/** @type {HTMLButtonElement|null} */
	const ctrlPlayPause = document.getElementById('ctrlPlayPause');
	/** @type {HTMLButtonElement|null} */
	const ctrlMute = document.getElementById('ctrlMute');
	/** @type {HTMLInputElement|null} */
	const ctrlVolume = document.getElementById('ctrlVolume');
	/** @type {HTMLElement|null} */
	const volumeDisplay = document.getElementById('volumeDisplay');
	/** @type {HTMLButtonElement|null} */
	const stopBtn = document.getElementById('stopBtn');

	// --- 3. Runtime State ---

	/** @type {Object|null} Active mpegts.js or Hls.js player instance */
	let player = null;
	/** @type {'mpegts'|'hls'} Currently active player engine */
	let currentEngine = 'mpegts';
	/** @type {PlayerStateValue} Current operational state of the player */
	let playerState = PlayerState.IDLE;
	/** @type {number} Timestamp of the last UI status update for throttling */
	let lastStatusUpdate = 0;
	/** @const {Map<string, string|null>} Cache for found/not-found logos */
	const logoCache = new Map();
	/** @type {AbortController|null} Controller to cancel pending playlist fetches */
	let playlistAbortController = null;
	/** @type {Symbol|null} Token to prevent race conditions during playlist reloads */
	let currentPlaylistToken = null;
	/** @type {Symbol|null} Token to track the most recent play request and prevent races */
	let currentPlayToken = null;
	/** @type {number|null} Active MPEG-TS bitrate polling interval */
	let bitrateTimer = null;
	/** @type {number|null} Delayed timer before starting MPEG-TS bitrate polling */
	let bitrateStartTimer = null;

	// --- 4. Core Helpers ---

	/**
	 * Detects the browser engine and its primary version.
	 * @returns {string} Formatted string with engine name and major version.
	 */
	const getBrowserDetails = () => {
		const ua = navigator.userAgent;
		const parsers = [
			{ key: 'Edg/', name: 'Chromium (Edge)' },
			{ key: 'Chrome/', name: 'Chromium (Chrome)' },
			{ key: 'Firefox/', name: 'Gecko (Firefox)' },
			{ key: 'Safari/', name: 'WebKit (Safari)', not: 'Chrome/' }
		];

		for (const p of parsers) {
			if (ua.includes(p.key) && (!p.not || !ua.includes(p.not))) {
				const match = ua.match(new RegExp(`${p.key.replace('/', '\\/')}(\\d+)`));
				return `${p.name} ${match ? match[1] : ''}`;
			}
		}
		return 'Unknown Engine';
	};

	/**
	 * Updates the internal player state with transition validation.
	 * @param {PlayerStateValue} next - The target PlayerState.
	 */
	const setPlayerState = (next) => {
		if (playerState === next) return;

		if (!VALID_PLAYER_STATE_TRANSITIONS[playerState]?.includes(next)) {
			debugLog(`[STATE] Invalid transition ignored: ${playerState} -> ${next}`, 'warn');
			// Always unlock UI on rejected transitions to prevent freezing
			toggleConfigUI(false);
			return;
		}
		playerState = next;
		debugLog(`[STATE] ${next}`, 'debug');
	};

	/**
	 * Determines if the current state justifies suppressing player errors.
	 * @returns {boolean}
	 */
	const shouldIgnoreError = () => IGNORE_PLAYER_ERRORS_WHILE.has(playerState);

	/**
	 * Cancels pending or running bitrate polling timers.
	 */
	const clearBitrateTimers = () => {
		if (bitrateStartTimer !== null) {
			clearTimeout(bitrateStartTimer);
			bitrateStartTimer = null;
		}
		if (bitrateTimer !== null) {
			clearInterval(bitrateTimer);
			bitrateTimer = null;
		}
	};

	/**
	 * Toggles the disabled state of main configuration UI elements.
	 * @param {boolean} disabled - Whether the elements should be disabled.
	 */
	const toggleConfigUI = (disabled) => {
		if (channelSelect) channelSelect.disabled = disabled;
		if (streamTypeSelect) streamTypeSelect.disabled = disabled;
		if (qualitySelect) qualitySelect.disabled = disabled;
		if (deinterlaceCheck) deinterlaceCheck.disabled = disabled;
	};

	/**
	 * Dynamically loads a vendor library via vendor-loader if not already present.
	 * @param {'hls'|'mpegts'} name - Vendor library key.
	 * @param {string} globalCheck - The global variable to check (e.g., 'Hls').
	 * @returns {Promise<void>}
	 */
	const loadLibrary = async (name, globalCheck) => {
		if (window[globalCheck]) return;
		debugLog(`[LIB] Loading: ${name}`);
		await window.loadVendorScript(name);
		debugLog(`[LIB] Loaded: ${globalCheck}`);
		if (globalCheck === 'mpegts' && window.mpegts) {
			mpegts.LoggingControl.enableAll = DEBUG_MODE;
			mpegts.LoggingControl.enableDebug = DEBUG_MODE;
			mpegts.LoggingControl.enableLog = DEBUG_MODE;
			mpegts.LoggingControl.enableInfo = DEBUG_MODE;
			mpegts.LoggingControl.enableWarn = DEBUG_MODE;
			mpegts.LoggingControl.enableError = true;
		}
	};

	/**
	 * Safely updates element text if the element exists and changed.
	 * @param {HTMLElement|null} el - The target element.
	 * @param {string} text - The text to set.
	 */
	const safeText = (el, text) => {
		if (el && el.textContent !== text) el.textContent = text;
	};

	// --- 5. Volume Management ---

	/**
	 * Batches volume UI updates into a single animation frame.
	 */
	function syncVolumeUI() {
		if (!ctrlVolume) return;

		const value = parseFloat(ctrlVolume.value);
		const isMuted = value === 0 || (videoElement && videoElement.muted);
		const percent = isMuted ? UI_TEXT.MUTED : `${Math.round(value * 100)}%`;

		requestAnimationFrame(() => {
			safeText(volumeDisplay, percent);
			if (ctrlMute) {
				ctrlMute.setAttribute('uk-icon', isMuted ? 'mute' : 'volume');
				ctrlMute.classList.toggle('uk-text-warning', isMuted);
			}
			ctrlVolume.classList.toggle('uk-text-muted', isMuted);
			if (volumeDisplay) {
				volumeDisplay.classList.toggle('uk-text-emphasis', isMuted);
				volumeDisplay.classList.toggle('uk-text-warning', isMuted);
			}
		});
	}

	// --- 6. Status & Logo Management ---

	/**
	 * Transitions the application to the playing state.
	 * @param {string} name - The station name.
	 */
	function markAsPlaying(name) {
		if (playerState !== PlayerState.LOADING) return;

		setPlayerState(PlayerState.PLAYING);
		toggleConfigUI(false);
		updateStatus(`${UI_TEXT.PLAYING}${name}`, 'success', true, true);
	}

	/**
	 * Displays a status message in the UI with throttling and log levels.
	 * @param {string} message - Message text.
	 * @param {string} [type='info'] - The alert type.
	 * @param {boolean} [logToConsole=true] - Log to browser console.
	 * @param {boolean} [force=false] - Bypass throttling.
	 */
	function updateStatus(message, type = 'info', logToConsole = true, force = false) {
		if (!statusInfo) return;

		const now = Date.now();
		if (!force && now - lastStatusUpdate < 800 && type === 'info') return;
		lastStatusUpdate = now;

		if (logToConsole) {
			if (type === 'error') console.error(`[STATUS] ${message}`);
			else if (type === 'warning') console.warn(`[STATUS] ${message}`);
			else debugLog(`[STATUS] ${message}`);
		}

		safeText(statusInfo, message);
		statusInfo.classList.remove(...Object.values(STATUS_CLASSES));
		statusInfo.classList.add(STATUS_CLASSES[type] || STATUS_CLASSES.info);
	}

	/**
	 * Updates the status UI with the smoothed streaming bitrate.
	 * @param {string} name - The station name.
	 * @param {number} currentBitrateMbit - The latest measured bitrate in Mbit/s.
	 * @param {number[]} historyBuffer - Reference to the engine's bitrate history array.
	 * @param {number} [maxHistory=4] - Maximum number of samples for smoothing.
	 */
	function updateBitrateUI(name, currentBitrateMbit, historyBuffer, maxHistory = 4) {
		if (playerState !== PlayerState.PLAYING || !statusInfo) return;

		historyBuffer.push(currentBitrateMbit);
		if (historyBuffer.length > maxHistory) historyBuffer.shift();

		const avgBitrate = historyBuffer.reduce((a, b) => a + b, 0) / historyBuffer.length;
		const statusText = `${UI_TEXT.PLAYING}${name} (${avgBitrate.toFixed(2)} Mbit/s)`;

		requestAnimationFrame(() => {
			statusInfo.classList.replace('uk-alert-success', 'uk-alert-primary');
			safeText(statusInfo, statusText);
		});
	}

	/**
	 * Updates channel logos with deduplicated priority lookup and caching.
	 * @async
	 * @param {string} name - Station name.
	 */
	async function updateLogo(name) {
		if (!name || name === UI_TEXT.DEFAULT_TITLE) return;

		const resolvePath = async (rawName) => {
			const filename = `${rawName.trim().toLowerCase()}.png`;
			const logoPath = `channellogos/${encodeURIComponent(filename)}`;

			if (logoCache.has(logoPath)) return logoCache.get(logoPath);

			return new Promise((resolve) => {
				const testImg = new Image();
				testImg.onload = () => {
					logoCache.set(logoPath, logoPath);
					resolve(logoPath);
				};
				testImg.onerror = () => {
					logoCache.set(logoPath, null);
					resolve(null);
				};
				testImg.src = logoPath;
			});
		};

		// Priority: Clean Name -> Original Name -> Name without HD suffix
		const stripped = name.replace(/^\d+\s+/, '');
		const candidates = [...new Set([
			stripped,
			name,
			stripped.replace(/\s+hd\d*$/i, '')
		])];

		let path = null;
		for (const candidate of candidates) {
			path = await resolvePath(candidate);
			if (path) break;
		}

		if (path && currentChannelLogo && playerPlaceholderLogo) {
			currentChannelLogo.src = path;
			currentChannelLogo.classList.remove('uk-invisible');
			playerPlaceholderLogo.src = path;
			playerPlaceholderLogo.style.opacity = '0.3';
		}
	}

	// --- 7. Player Lifecycle & Playlist ---

	/**
	 * Performs complete cleanup of the active player and resets UI.
	 * @param {Object} [options={}]
	 * @param {boolean} [options.silent=false] - Suppress the status update.
	 * @param {PlayerStateValue} [options.nextState=PlayerState.IDLE] - State after destruction.
	 */
	function destroyPlayer({ silent = false, nextState = PlayerState.IDLE } = {}) {
		clearBitrateTimers();

		if (playerState !== PlayerState.STOPPING) {
			setPlayerState(PlayerState.STOPPING);
		}

		if (player) {
			try {
				debugLog(`[CLEANUP] Destroying ${currentEngine} instance...`);
				if (currentEngine !== 'hls') {
					player.pause();
					player.unload();
					player.detachMediaElement();
				}
				player.destroy();
			} catch (e) {
				console.warn('Player cleanup warning:', e);
			}
			player = null;
		}

		if (videoElement) {
			videoElement.pause();
			videoElement.removeAttribute('src');
			videoElement.load();
		}

		if (ctrlPlayPause) ctrlPlayPause.setAttribute('uk-icon', 'play');

		toggleConfigUI(false);
		if (nextState !== PlayerState.STOPPING) {
			setPlayerState(nextState);
		}
		safeText(stationName, UI_TEXT.DEFAULT_TITLE);

		if (currentChannelLogo) {
			currentChannelLogo.classList.add('uk-invisible');
			currentChannelLogo.src = '/img/favicon.svg';
		}

		if (playerPlaceholderLogo) {
			playerPlaceholderLogo.src = '/img/favicon.svg';
			playerPlaceholderLogo.style.opacity = '0.1';
		}

		if (!silent) updateStatus(UI_TEXT.STOPPED, 'info', true, true);
	}

	/**
	 * Toggles the fullscreen state of the video element.
	 */
	function toggleFullscreen() {
		if (!videoElement || (playerState !== PlayerState.PLAYING && playerState !== PlayerState.LOADING)) return;

		debugLog(`[UI] Attempting Fullscreen on: ${getBrowserDetails()}`);

		const requestFn = videoElement.requestFullscreen
			|| videoElement.webkitRequestFullscreen
			|| videoElement.webkitEnterFullscreen;

		if (requestFn) {
			requestFn.call(videoElement)?.catch(() => {});
		}
	}

	/**
	 * Updates the deinterlace checkbox state based on the selected quality.
	 */
	function updateDeinterlaceState() {
		if (!qualitySelect || !deinterlaceCheck || !deinterlaceContainer) return;

		const selectedOption = qualitySelect.options[qualitySelect.selectedIndex];
		const isForbidden = selectedOption.hasAttribute('data-disable-deinterlace');
		const label = deinterlaceContainer.querySelector('label[for="deinterlaceCheck"]');

		if (isForbidden) {
			deinterlaceCheck.classList.add('uk-disabled');
			if (label) label.classList.add('uk-disabled', 'uk-text-muted');
			deinterlaceCheck.dataset.active = 'false';

			UIkit.tooltip(deinterlaceContainer, { title: UI_TEXT.DEINTERLACE_UNAVAILABLE, delay: '300' });
			deinterlaceContainer.style.setProperty('cursor', 'not-allowed', 'important');
		} else {
			deinterlaceCheck.classList.remove('uk-disabled');
			if (label) label.classList.remove('uk-disabled', 'uk-text-muted');
			deinterlaceCheck.dataset.active = 'true';

			const tooltip = UIkit.tooltip(deinterlaceContainer);
			if (tooltip) tooltip.$destroy();
			deinterlaceContainer.style.cursor = '';
		}
	}

	/**
	 * Parses raw M3U data and updates the channel dropdown.
	 * @param {string} content - Raw M3U string.
	 * @throws {Error} If no valid channels are found.
	 */
	function parseM3U(content) {
		if (!channelSelect) return;
		const lines = content.replace(/\r/g, '').split('\n').filter((l) => l.trim() !== '');
		const previousText = channelSelect.options[channelSelect.selectedIndex]?.text;

		channelSelect.innerHTML = `<option value="">${UI_TEXT.CHOOSE_CHANNEL}</option>`;
		let count = 0;
		let currentName = null;

		lines.forEach((line) => {
			const cleanLine = line.trim();
			if (cleanLine.startsWith('#EXTINF:')) {
				currentName = cleanLine.split(',').slice(1).join(',') || 'Unknown Station';
			} else if (/^https?:\/\//i.test(cleanLine)) {
				const stationTitle = currentName || 'Unknown Station';
				try {
					const url = new URL(cleanLine);
					const vdrPath = url.pathname.substring(1) + url.search;
					channelSelect.add(new Option(stationTitle, `${PROXY_PATH}?path=${vdrPath}`));
					count++;
				} catch {
					console.warn('Invalid URL in M3U:', cleanLine);
				}
				currentName = null;
			}
		});

		if (count === 0) throw new Error('Playlist empty.');
		if (previousText) {
			const optToRestore = Array.from(channelSelect.options).find((o) => o.text === previousText);
			if (optToRestore) channelSelect.value = optToRestore.value;
		}
		updateStatus(`${count}${UI_TEXT.READY}`, 'success', true, true);
	}

	/**
	 * Fetches the M3U playlist from the server.
	 * @async
	 * @param {number} [attempt=1] - Retry attempt.
	 * @param {string|null} [forcedActiveStation=null] - Station to restart after load.
	 * @param {boolean} [isInitial=false] - Initial page load flag.
	 */
	async function loadPlaylist(attempt = 1, forcedActiveStation = null, isInitial = false) {
		if (!channelSelect) return;

		if (attempt === 1) {
			if (playlistAbortController) playlistAbortController.abort();
			playlistAbortController = new AbortController();
			currentPlaylistToken = Symbol();
		}
		const token = currentPlaylistToken;

		const activeStation = forcedActiveStation
			|| ((player && stationName && stationName.textContent !== UI_TEXT.DEFAULT_TITLE)
				? stationName.textContent : null);

		toggleConfigUI(true);

		if (activeStation && attempt === 1) {
			updateStatus(`Updating settings for ${activeStation}...`, 'info', true, true);
			destroyPlayer({ silent: true });
			setPlayerState(PlayerState.LOADING);
			await new Promise((r) => setTimeout(r, 800));
		} else if (!activeStation && attempt === 1) {
			updateStatus(isInitial ? UI_TEXT.LOADING : UI_TEXT.RELOADING, 'info', true, true);
		}

		let qualityPath = 'EXT';
		if (qualitySelect?.value !== 'DEFAULT') qualityPath += `;QUALITY=${qualitySelect.value}`;

		try {
			const isDeinterlaceValid = deinterlaceCheck?.checked && deinterlaceCheck.dataset.active !== 'false';
			if (isDeinterlaceValid) qualityPath += ';DEINTERLACE=true';

			saveSettings();

			const response = await fetch(`${PROXY_PATH}?path=${qualityPath}/channels.m3u`, {
				cache: 'no-store',
				signal: playlistAbortController.signal
			});

			if (!response.ok) throw new Error(`HTTP ${response.status}`);

			const data = await response.text();
			if (token !== currentPlaylistToken) return;

			if (!data.trim()) {
				if (attempt < 3) {
					console.warn(`Empty playlist, retry ${attempt}...`);
					await new Promise((r) => setTimeout(r, 1000));
					return loadPlaylist(attempt + 1, activeStation);
				}
				throw new Error(UI_TEXT.ERR_EMPTY);
			}

			parseM3U(data);
			toggleConfigUI(false);

			if (activeStation) {
				setTimeout(() => {
					if (token !== currentPlaylistToken) return;

					const opt = Array.from(channelSelect.options).find((o) => o.text === activeStation);
					if (opt) {
						play(opt.value, opt.text);
					} else if (playerState === PlayerState.LOADING) {
						setPlayerState(PlayerState.IDLE);
					} else {
						console.warn(`${activeStation} ${UI_TEXT.NOT_FOUND}`);
						setPlayerState(PlayerState.IDLE);
					}
				}, 1200);
			}
		} catch (err) {
			if (err.name === 'AbortError') return;

			if (attempt < 3 && err instanceof TypeError) {
				console.warn(`Fetch flood protection active. Retry ${attempt}...`);
				await new Promise((r) => setTimeout(r, 1000 * attempt));
				return loadPlaylist(attempt + 1, activeStation);
			}

			setPlayerState(PlayerState.IDLE);
			toggleConfigUI(false);
			updateStatus(UI_TEXT.ERR_LOAD + err.message, 'warning', true, true);
		}
	}

	/**
	 * Initializes and starts the HLS or mpegts.js player for a specific channel.
	 * @param {string} url - Proxy URL of the stream.
	 * @param {string} name - Display name of the station.
	 */
	async function play(url, name) {
		if (!url || !videoElement || playerState === PlayerState.STOPPING) return;

		const mode = streamTypeSelect?.value || 'ts';
		debugLog(`[PLAY] Requested mode: ${mode.toUpperCase()} for ${name}`);

		clearBitrateTimers();

		try {
			if (mode === 'hls') {
				await loadLibrary('hls', 'Hls');
				currentEngine = 'hls';
			} else {
				await loadLibrary('mpegts', 'mpegts');
				currentEngine = 'mpegts';
			}
		} catch {
			updateStatus('Library load failed', 'error');
			return;
		}

		const playToken = Symbol('playIntent');
		currentPlayToken = playToken;

		const streamUrl = url.startsWith('http') ? url : window.location.origin + url;
		const finalUrl = mode === 'hls' ? `${streamUrl}&mode=hls` : streamUrl;

		debugLog(`[PLAY] URL: ${finalUrl}`);

		if (playerState !== PlayerState.LOADING) {
			destroyPlayer({ silent: true, nextState: PlayerState.LOADING });
		}

		safeText(stationName, name);
		updateLogo(name);
		updateStatus(`${UI_TEXT.CONNECTING}${name}...`, 'info', true, true);
		toggleConfigUI(true);

		if (currentPlayToken !== playToken) {
			toggleConfigUI(false);
			return;
		}

		// --- HLS Engine ---
		if (currentEngine === 'hls') {
			const browserInfo = getBrowserDetails();
			const canNative = videoElement.canPlayType('application/vnd.apple.mpegurl');

			if (canNative && (FORCE_NATIVE_HLS || !Hls.isSupported())) {
				debugLog(`[HLS] Engine: ${browserInfo} -> Using Native WebKit HLS (Forced: ${FORCE_NATIVE_HLS})`);

				videoElement.src = finalUrl;
				videoElement.addEventListener('canplay', () => {
					if (currentPlayToken === playToken) {
						markAsPlaying(name);
						videoElement.play().catch((e) => debugLog(`[HLS] Native play failed: ${e.message}`, 'error'));
					}
				}, { once: true });

				player = {
					destroy: () => {
						videoElement.pause();
						videoElement.removeAttribute('src');
						videoElement.load();
					}
				};
			} else if (Hls.isSupported()) {
				debugLog(`[HLS] Engine: ${browserInfo} -> Using Hls.js (MSE)`);
				const hls = new Hls({ debug: false, enableWorker: true, lowLatencyMode: true });
				player = hls;
				hls.loadSource(finalUrl);
				hls.attachMedia(videoElement);

				const bitrateHistory = [];

				hls.on(Hls.Events.FRAG_BUFFERED, (event, data) => {
					if (currentPlayToken !== playToken || playerState !== PlayerState.PLAYING) return;
					const { stats, duration } = data.frag;
					const bytes = stats.total || stats.loaded;
					if (duration > 0 && bytes > 0) {
						updateBitrateUI(name, (bytes * 8) / duration / 1000000, bitrateHistory);
					}
				});

				hls.on(Hls.Events.MEDIA_ATTACHED, () => {
					if (currentPlayToken === playToken) {
						markAsPlaying(name);
						videoElement.play().catch(() => {});
					}
				});

				hls.on(Hls.Events.ERROR, (event, data) => {
					if (data.fatal) destroyPlayer({ silent: false, nextState: PlayerState.ERROR });
					else if (data.details === 'bufferStalledError') hls.startLoad();
				});
			}
			return;
		}

		// --- MPEGTS Engine ---
		player = mpegts.createPlayer({
			type: 'mpegts', isLive: true, url: finalUrl
		}, {
			enableStashBuffer: false,
			liveBufferLatencyChasing: true,
			reuseInternalLoader: false
		});

		const localPlayer = player;
		const speedHistory = [];

		player.on(mpegts.Events.ERROR, () => {
			if (player !== localPlayer || shouldIgnoreError()) return;
			destroyPlayer({ silent: true, nextState: PlayerState.ERROR });
		});

		player.on(mpegts.Events.MEDIA_INFO, () => {
			if (player !== localPlayer) return;
			markAsPlaying(name);
		});

		player.attachMediaElement(videoElement);

		const startMpegtsMonitor = () => {
			bitrateStartTimer = null;
			if (player !== localPlayer) return;

			bitrateTimer = setInterval(() => {
				if (player !== localPlayer || playerState !== PlayerState.PLAYING) return;
				const stats = player.statisticsInfo;
				if (!stats || typeof stats.speed === 'undefined') return;

				// speed is in KB/s -> convert to Mbit/s
				updateBitrateUI(name, (stats.speed * 8) / 1000, speedHistory, 3);
			}, 3000);
		};

		try {
			player.load();
			bitrateStartTimer = setTimeout(startMpegtsMonitor, 2000);
			setTimeout(() => { if (player === localPlayer) videoElement.play().catch(() => {}); }, 500);
		} catch {
			updateStatus(UI_TEXT.ERR_STARTUP, 'error', true, true);
		}
	}

	/**
	 * Saves current UI settings to localStorage.
	 */
	function saveSettings() {
		if (streamTypeSelect) writeStorage('playerStreamMode', streamTypeSelect.value);
		if (qualitySelect) writeStorage('playerQuality', qualitySelect.value);
		if (deinterlaceCheck) writeStorage('playerDeinterlace', deinterlaceCheck.checked);
	}

	// --- 8. Controls & Event Binding ---

	const handlePlayPause = () => {
		const opt = channelSelect?.options[channelSelect.selectedIndex];

		if (player && playerState === PlayerState.PLAYING) {
			if (videoElement?.paused) {
				videoElement.play().catch(() => {});
			} else {
				videoElement?.pause();
			}
		} else if ((playerState === PlayerState.IDLE || playerState === PlayerState.ERROR) && opt?.value) {
			debugLog(`[UI] Restarting stream from state: ${playerState}`);
			play(opt.value, opt.text);
		}
	};

	const handleFullscreenChange = () => {
		if (!videoElement) return;
		const isFullscreen = !!(document.fullscreenElement || document.webkitFullscreenElement);
		videoElement.controls = isFullscreen;
		debugLog(`[UI] Fullscreen state changed. Native controls: ${isFullscreen}`);
	};

	ctrlPlayPause?.addEventListener('click', handlePlayPause);
	stopBtn?.addEventListener('click', () => {
		if (playlistAbortController) playlistAbortController.abort();
		destroyPlayer();
	});

	ctrlMute?.addEventListener('click', () => {
		if (!videoElement || !ctrlVolume) return;

		const newMuteState = !videoElement.muted;
		videoElement.muted = newMuteState;

		if (!newMuteState && parseFloat(ctrlVolume.value) === 0) {
			ctrlVolume.value = 0.1;
			videoElement.volume = 0.1;
		}

		syncVolumeUI();
	});

	ctrlVolume?.addEventListener('input', (e) => {
		if (!videoElement) return;
		const val = parseFloat(e.target.value);
		videoElement.volume = val;
		videoElement.muted = (val === 0);
		syncVolumeUI();
	});

	ctrlVolume?.addEventListener('change', () => {
		ctrlVolume.blur();
		syncVolumeUI();
	});

	document.querySelectorAll('[data-action="videoFullscreen"]').forEach((btn) => {
		btn.addEventListener('click', toggleFullscreen);
	});

	videoElement?.addEventListener('dblclick', toggleFullscreen);

	// Restore settings before loading playlist
	syncVolumeUI();

	const savedMode = readStorage('playerStreamMode');
	if (savedMode && streamTypeSelect) streamTypeSelect.value = savedMode;

	const savedQuality = readStorage('playerQuality');
	if (savedQuality && qualitySelect) qualitySelect.value = savedQuality;

	const savedDeinterlace = readStorage('playerDeinterlace');
	if (savedDeinterlace !== null && deinterlaceCheck) {
		deinterlaceCheck.checked = (savedDeinterlace === 'true');
	}

	if (channelSelect) {
		loadPlaylist(1, null, true);

		let configTimeout;
		const debouncedLoad = () => {
			clearTimeout(configTimeout);
			configTimeout = setTimeout(loadPlaylist, 500);
		};

		qualitySelect?.addEventListener('change', () => {
			updateDeinterlaceState();
			debouncedLoad();
		});
		streamTypeSelect?.addEventListener('change', debouncedLoad);
		deinterlaceCheck?.addEventListener('change', debouncedLoad);

		updateDeinterlaceState();

		channelSelect.addEventListener('change', (e) => {
			const opt = e.target.options[e.target.selectedIndex];
			if (opt?.value) play(opt.value, opt.text);
		});

		videoElement?.addEventListener('play', () => ctrlPlayPause?.setAttribute('uk-icon', 'pause'));
		videoElement?.addEventListener('pause', () => {
			if (ctrlPlayPause) ctrlPlayPause.setAttribute('uk-icon', 'play');
			if (playerState === PlayerState.PLAYING && stationName && !videoElement.ended) {
				updateStatus(`${UI_TEXT.PAUSED}${stationName.textContent}`, 'info', false);
			}
		});

		document.addEventListener('fullscreenchange', handleFullscreenChange);
		document.addEventListener('webkitfullscreenchange', handleFullscreenChange);
	}

	const savedVolume = readStorage('playerVolume');
	const savedMuteState = readStorage('playerMuted');
	if (savedVolume !== null && ctrlVolume && videoElement) {
		const vol = parseFloat(savedVolume);
		ctrlVolume.value = vol;
		videoElement.volume = vol;
		videoElement.muted = (savedMuteState === 'true') || (vol === 0);
		syncVolumeUI();
	}

	videoElement?.addEventListener('volumechange', () => {
		if (!ctrlVolume || !videoElement) return;
		ctrlVolume.value = videoElement.volume;
		writeStorage('playerVolume', videoElement.volume);
		writeStorage('playerMuted', videoElement.muted);
		syncVolumeUI();
	});

});


// vim: ts=4 sw=4 noet:
// kate: space-indent off; indent-width 4; mixed-indent off;
