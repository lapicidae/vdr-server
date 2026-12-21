/**
 * VDR-Server Docker Web Interface - Core UI & Navigation
 * Handles dynamic component loading (Header/Footer), navigation state, and general UI utility.
 * * @requires UIkit 3.x (https://getuikit.com/)
 */

(window.onAppReady || ((fn) => document.addEventListener('DOMContentLoaded', fn)))(async () => {

	// --- 1. DOM Element References ---
	/** @type {HTMLElement|null} */
	const toTop = document.getElementById('back-to-top');
	/** @type {HTMLElement|null} */
	const placeholderSpinner = document.getElementById('placeholder-spinner');

	// --- 2. Component Loading Logic ---

	/**
	 * Shared logic to fetch and inject external HTML components into the DOM.
	 * @async
	 * @param {string} file - Path to the HTML file to fetch.
	 * @param {string} containerId - ID of the target DOM element.
	 * @returns {Promise<boolean>} True if injection was successful, false otherwise.
	 */
	async function injectComponent(file, containerId) {
		const container = document.getElementById(containerId);
		if (!container) return false;

		try {
			const response = await fetch(file);
			if (!response.ok) throw new Error(`HTTP error! status: ${response.status}`);
			const html = await response.text();
			container.innerHTML = html;
			return true;
		} catch (error) {
			console.error(`[UI] Error loading ${file}:`, error);
			return false;
		}
	}

	/**
	 * Orchestrates the loading of global UI parts (Header, Footer) and initializes UIkit components.
	 * @async
	 * @returns {Promise<void>}
	 */
	async function initGlobalUI() {
		// Load Header and Footer in parallel for better performance
		const [navLoaded, footerLoaded] = await Promise.all([
			injectComponent('/navigation.html', 'navigation-include'),
			injectComponent('/footer.html', 'footer-include')
		]);

		if (navLoaded) {
			const headerContainer = document.getElementById('navigation-include');
			
			// Hide loading spinner once navigation is injected
			if (placeholderSpinner) placeholderSpinner.setAttribute('hidden', '');

			// Trigger UIkit update to recognize newly injected DOM elements
			UIkit.update(document.body, 'update');

			// Specifically initialize navbar and sticky components if present
			const nav = headerContainer.querySelector('[uk-navbar]');
			const sticky = headerContainer.querySelector('[uk-sticky]');
			if (nav) UIkit.navbar(nav);
			if (sticky) UIkit.sticky(sticky);

			updateNavigationState(headerContainer);
		}
	}

	/**
	 * Synchronizes navigation links with the current URL path and handles accordion states.
	 * @param {HTMLElement} container - The container element holding the navigation links.
	 * @returns {void}
	 */
	function updateNavigationState(container) {
		const currentPath = window.location.pathname;
		const navLinks = container.querySelectorAll('ul.uk-navbar-nav a, ul.uk-nav a, ul.uk-nav-primary a');

		navLinks.forEach(link => {
			const href = link.getAttribute('href');
			if (!href || href === '#' || href.startsWith('javascript:')) return;
			
			// Normalize link path for comparison using the origin
			const linkPath = new URL(link.href, window.location.origin).pathname;

			if (linkPath === currentPath || (currentPath === '/' && linkPath === '/index.html')) {
				const parentLi = link.closest('li');
				if (parentLi) {
					parentLi.classList.add('uk-active');
					
					// Traverse upwards to activate and open parent menu items
					let ancestor = parentLi.parentElement.closest('li');
					while (ancestor) {
						ancestor.classList.add('uk-active');
						
						// If inside an off-canvas navigation, ensure accordions are expanded
						if (ancestor.classList.contains('uk-parent') && link.closest('.uk-offcanvas-bar')) {
							ancestor.classList.add('uk-open');
							
							// Force visibility of sub-menus (UIkit sometimes keeps them hidden via attribute)
							const subNav = ancestor.querySelector('ul');
							if (subNav) subNav.removeAttribute('hidden');
						}
						ancestor = ancestor.parentElement.closest('li');
					}
				}
			}
		});

		// Re-initialize all Nav components to ensure UIkit manages the injected state
		UIkit.nav(container.querySelectorAll('ul[uk-nav]'));
	}

	// --- 3. UI Helper Utilities ---

	/**
	 * Replaces host placeholders (myHost:PORT) in specific elements with the current server host.
	 * Uses innerHTML to preserve nested structures like list items.
	 * @returns {void}
	 */
	const replaceHostPlaceholders = () => {
		const items = document.querySelectorAll(".url_replace, .host_replace");
		const newHost = window.location.host;
		const oldHost = "myHost:PORT";

		if (newHost && items.length) {
			const searchRegex = new RegExp(oldHost, 'g');
			items.forEach(el => {
				if (el.innerHTML.includes(oldHost)) {
					el.innerHTML = el.innerHTML.replace(searchRegex, newHost);
				}
			});
		}
	};

	/**
	 * Initializes the scroll-based visibility logic for the 'back-to-top' button.
	 * @returns {void}
	 */
	const handleToTop = () => {
		if (!toTop) return;

		window.addEventListener('scroll', () => {
			const passed = window.scrollY > (window.innerHeight * 0.5);
			if (passed && toTop.hasAttribute('hidden')) {
				toTop.removeAttribute('hidden');
				UIkit.util.addClass(toTop, 'uk-animation-fade');
			} else if (!passed && !toTop.hasAttribute('hidden')) {
				toTop.setAttribute('hidden', '');
			}
		});
	};

	/**
	 * Initializes the theme toggle button and OS-level preference syncing.
	 * Must run after initGlobalUI() so dynamically injected #theme-toggler exists.
	 * @returns {void}
	 */
	const initThemeHandler = () => {
		/** @type {HTMLElement|null} */
		const themeToggler = document.getElementById('theme-toggler');
		/** @type {HTMLLinkElement|null} */
		const lightLink = document.getElementById('theme-light');
		/** @type {HTMLLinkElement|null} */
		const darkLink = document.getElementById('theme-dark');
		if (!themeToggler || !lightLink || !darkLink || typeof window.applyTheme !== 'function') return;

		/** @type {MediaQueryList} */
		const darkQuery = window.matchMedia('(prefers-color-scheme: dark)');

		/**
		 * Ensures the correct icon is visible on page load without breaking UIkit toggle state.
		 * @param {string} currentTheme - The theme currently in use.
		 * @returns {void}
		 */
		const initIconState = (currentTheme) => {
			document.querySelectorAll('.theme-icon-toggle').forEach((icon) => {
				const targetIconFor = icon.getAttribute('data-theme-icon');
				icon.hidden = (targetIconFor === currentTheme);
			});
		};

		const effectiveTheme = document.documentElement.getAttribute('data-theme')
			|| (darkQuery.matches ? 'dark' : 'light');
		initIconState(effectiveTheme);

		themeToggler.addEventListener('click', () => {
			// Do not call preventDefault() so UIkit's uk-toggle fade animation runs.
			const current = document.documentElement.getAttribute('data-theme');
			const next = current === 'dark' ? 'light' : 'dark';
			window.applyTheme(next, true);
		});

		darkQuery.addEventListener('change', (event) => {
			if (!window.getSavedTheme?.()) {
				const systemTheme = event.matches ? 'dark' : 'light';
				const current = document.documentElement.getAttribute('data-theme');
				if (current !== systemTheme) {
					window.applyTheme(systemTheme, false);
					UIkit.toggle(themeToggler).toggle();
				}
			}
		});
	};

	/**
	 * Initializes client-side live filtering on directory listing pages (index.cgi).
	 * No-op when #dir-filter or #dir-list is absent.
	 * @returns {void}
	 */
	const initDirectoryFilter = () => {
		/** @type {HTMLInputElement|null} */
		const input = document.getElementById('dir-filter');
		/** @type {HTMLElement|null} */
		const list = document.getElementById('dir-list');
		if (!input || !list) return;

		/** @type {HTMLElement|null} */
		const countEl = document.getElementById('dir-filter-count');
		/** @type {HTMLElement|null} */
		const emptyEl = document.getElementById('dir-filter-empty');

		const items = Array.from(list.children)
			.filter((el) => !el.hasAttribute('data-dir-parent'))
			.map((el) => ({
				el,
				text: (el.querySelector('.uk-link-heading')?.textContent || el.textContent || '').toLowerCase()
			}));

		const total = items.length;
		const applyFilter = () => {
			const query = input.value.trim().toLowerCase();
			let visible = 0;

			for (const item of items) {
				const match = !query || item.text.includes(query);
				item.el.hidden = !match;
				if (match) visible++;
			}

			if (countEl && total > 0) {
				countEl.textContent = query ? `${visible} / ${total}` : String(total);
				countEl.hidden = false;
			}
			if (emptyEl) {
				emptyEl.hidden = !(query && visible === 0);
			}
		};

		input.addEventListener('input', applyFilter);
		input.addEventListener('keydown', (e) => {
			if (e.key === 'Escape' && input.value) {
				input.value = '';
				applyFilter();
			}
		});

		applyFilter();
	};

	// --- 4. Initialization Execution ---

	// Start global UI injection
	await initGlobalUI();

	// Execute general helpers
	initThemeHandler();
	initDirectoryFilter();
	replaceHostPlaceholders();
	handleToTop();

});


// vim: ts=4 sw=4 noet:
// kate: space-indent off; indent-width 4; mixed-indent off;
