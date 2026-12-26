#!/bin/sh
#
# Generate a UIkit-based directory listing with Lightbox support.

set -eu

# Blacklisted directory names (single source of truth for access & listing)
readonly BLACKLIST='cgi-bin css error font hls img js'


###############################################################################
# Utility Functions
###############################################################################

#######################################
# Send an HTTP error response with redirect to the matching error page.
# Arguments:
#   $1 - HTTP status code (e.g. 403, 404).
#   $2 - HTTP reason phrase (e.g. Forbidden).
#######################################
send_error() {
	printf 'Status: %s %s\r\n' "$1" "$2"
	printf 'Content-Type: text/html\r\n\r\n'
	printf '<!DOCTYPE html>\n<html>\n\t<head>\n\t\t<meta http-equiv="Refresh" content="0.2; url=/error/%s.html">\n\t</head>\n</html>\n' "$1"
	exit 0
}

#######################################
# Escape special HTML characters in text or attribute values.
# Arguments:
#   $1 - Input string.
#######################################
html_escape() {
	printf '%s' "$1" | sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g' -e 's/"/\&quot;/g'
}

#######################################
# Render directory or file listing entries in a single awk pass.
# Arguments:
#   $1 - Entry type ('dir' or 'file').
#######################################
render_entries() {
	awk -v mode="$1" -v blacklist=" ${BLACKLIST} " '
		function html_esc(s) {
			gsub(/&/, "\\&amp;", s)
			gsub(/</, "\\&lt;", s)
			gsub(/>/, "\\&gt;", s)
			gsub(/"/, "\\&quot;", s)
			return s
		}
		function url_enc(s) {
			gsub(/%/, "%25", s)
			gsub(/ /, "%20", s)
			gsub(/#/, "%23", s)
			gsub(/\?/, "%3F", s)
			gsub(/&/, "%26", s)
			gsub(/"/, "%22", s)
			return s
		}
		length($0) == 0 { next }
		mode == "dir" {
			if (index(blacklist, " " $0 " ") > 0) next
			h = html_esc($0)
			u = url_enc($0)
			printf "\t\t\t\t\t\t<li>\n"
			printf "\t\t\t\t\t\t\t<a href=\"%s/\" class=\"uk-link-toggle\">\n", u
			printf "\t\t\t\t\t\t\t\t<span uk-icon=\"folder\" class=\"uk-margin-small-right\"></span>\n"
			printf "\t\t\t\t\t\t\t\t<span class=\"uk-link-heading\">%s/</span>\n", h
			printf "\t\t\t\t\t\t\t</a>\n"
			printf "\t\t\t\t\t\t</li>\n"
			next
		}
		{
			h = html_esc($0)
			u = url_enc($0)
			if (match($0, /\.[^.]+$/)) {
				ext = tolower(substr($0, RSTART + 1))
				stem = substr($0, 1, RSTART - 1)
			} else {
				ext = ""
				stem = $0
			}
			if (ext ~ /^(jpg|jpeg|png|gif|svg|webp|bmp)$/) {
				sh = html_esc(stem)
				printf "\t\t\t\t\t\t<li>\n"
				printf "\t\t\t\t\t\t\t<div class=\"uk-inline\">\n"
				printf "\t\t\t\t\t\t\t\t<a href=\"%s\" class=\"uk-link-toggle lb-link\" data-alt=\"%s Logo\" data-caption=\"%s\">\n", u, sh, sh
				printf "\t\t\t\t\t\t\t\t\t<span uk-icon=\"image\" class=\"uk-margin-small-right\"></span>\n"
				printf "\t\t\t\t\t\t\t\t\t<span class=\"uk-link-heading\">%s</span>\n", h
				printf "\t\t\t\t\t\t\t\t</a>\n"
				printf "\t\t\t\t\t\t\t\t<div class=\"uk-drop uk-dropdown uk-hidden-touch uk-background-secondary\" uk-dropdown=\"mode: hover; pos: right-center; delay-show: 300; delay-hide: 125; offset: 15\">\n"
				printf "\t\t\t\t\t\t\t\t\t<img src=\"%s\" class=\"uk-width-small\" alt=\"Preview\" loading=\"lazy\">\n", u
				printf "\t\t\t\t\t\t\t\t</div>\n"
				printf "\t\t\t\t\t\t\t</div>\n"
				printf "\t\t\t\t\t\t</li>\n"
			} else {
				printf "\t\t\t\t\t\t<li>\n"
				printf "\t\t\t\t\t\t\t<a href=\"%s\" class=\"uk-link-toggle\" target=\"_blank\">\n", u
				printf "\t\t\t\t\t\t\t\t<span uk-icon=\"file\" class=\"uk-margin-small-right\"></span>\n"
				printf "\t\t\t\t\t\t\t\t<span class=\"uk-link-heading\">%s</span>\n", h
				printf "\t\t\t\t\t\t\t</a>\n"
				printf "\t\t\t\t\t\t</li>\n"
			}
		}
	'
}


###############################################################################
# Main Logic
###############################################################################

REQUEST_URI="${REQUEST_URI:-/}"
SCRIPT_NAME="${SCRIPT_NAME:-}"
REL_PATH="${REQUEST_URI#"${SCRIPT_NAME}"}"
TARGET_DIR="..${REL_PATH}"

# Reject path traversal and blacklisted path segments
case "/${REL_PATH}/" in
	*/../*) send_error 403 "Forbidden" ;;
esac

for item in $BLACKLIST; do
	case "/${REL_PATH}/" in
		*"/${item}/"*) send_error 403 "Forbidden" ;;
	esac
done

# Check if the requested directory exists
if [ ! -d "$TARGET_DIR" ]; then
	send_error 404 "Not Found"
fi

# Remove leading and trailing slashes
TITLE="${REQUEST_URI#/}"
TITLE="${TITLE%/}"
TITLE_ESC=$(html_escape "$TITLE")
URI_ESC=$(html_escape "$REQUEST_URI")

printf 'Content-Type: text/html\r\n\r\n'

cat << EOH
<!DOCTYPE html>
<html lang="en">
	<head>
		<title>${TITLE_ESC} | vdr-server @ docker</title>
		<meta charset="UTF-8">
		<meta name="viewport" content="width=device-width, initial-scale=1">
		<meta name="color-scheme" content="light dark">
		<meta name="darkreader-lock">
		<link rel="icon" type="image/svg+xml" href="/img/favicon.svg" sizes="any">
		<link rel="shortcut icon" href="/favicon.ico" />
		<link rel="apple-touch-icon" sizes="180x180" href="/img/apple-touch-icon.png">
		<link rel="manifest" href="/site.webmanifest">
		<link id="theme-light" rel="stylesheet" href="/css/uikit.min.css" onerror="this.onerror=null;this.href='https://cdn.jsdelivr.net/npm/uikit@latest/dist/css/uikit.min.css';">
		<link id="theme-dark" rel="stylesheet" href="/css/uikit.elements.css">
		<script src="/js/vendor-loader.js"></script>
	</head>
	<body class="uk-background-default">
		<!-- Navigation & Off-Canvas -->
		<header id="navigation-include" class="uk-position-top uk-height-max-small"></header>
		<div class="uk-flex uk-flex-center uk-flex-middle" uk-height-placeholder="#navigation-include">
			<div id="placeholder-spinner" uk-spinner="ratio: 1.5"></div>
		</div>
		<!-- Content -->
		<main class="uk-section" data-uk-height-viewport="expand: true">
			<div class="uk-container">
				<div class="uk-card uk-card-default uk-card-body uk-box-shadow-medium uk-border-rounded">
					<div class="uk-flex uk-flex-middle uk-flex-between uk-flex-wrap uk-grid-small uk-margin-bottom" uk-grid>
						<h3 class="uk-card-title uk-margin-remove uk-width-auto">
							<span uk-icon="icon: folder; ratio: 1.5" class="uk-margin-small-right"></span>
							Index of ${URI_ESC}
						</h3>
						<div class="uk-flex uk-flex-middle uk-width-1-1 uk-width-auto@s">
							<div class="uk-search uk-search-default uk-width-expand uk-width-medium@s">
								<span uk-search-icon></span>
								<input id="dir-filter" class="uk-search-input uk-border-rounded" type="search" placeholder="Filter..." aria-label="Filter directory listing" autocomplete="off">
							</div>
							<span id="dir-filter-count" class="uk-badge uk-margin-small-left uk-text-nowrap" hidden></span>
						</div>
					</div>
					<ul id="dir-list" class="uk-list uk-list-divider uk-list-large" uk-lightbox="toggle: .lb-link; animation: slide">
EOH

# Show "Parent Directory" only if we are deeper than 2 slashes
SLASH_COUNT=$(printf '%s' "$REQUEST_URI" | tr -dc '/' | wc -c)
if [ "$SLASH_COUNT" -gt 2 ]; then
	cat << EOH
						<li data-dir-parent>
							<a href=".." class="uk-link-text uk-text-bold">
								<span uk-icon="reply" class="uk-margin-small-right"></span>Parent Directory
							</a>
						</li>
EOH
fi

# Process Directories
find "$TARGET_DIR" -maxdepth 1 -mindepth 1 -type d -printf '%f\n' | sort -bfiV | render_entries dir

# Process Files
find -L "$TARGET_DIR" -maxdepth 1 -mindepth 1 -type f -printf '%f\n' | sort -bfiV | render_entries file

cat << EOT
					</ul>
					<p id="dir-filter-empty" class="uk-text-muted uk-text-center uk-margin" hidden>No matching entries.</p>
				</div>
			</div>
		</main>
		<!-- Totop -->
		<div id="back-to-top" class="uk-position-fixed uk-position-bottom-right uk-position-large uk-light uk-position-z-index-highest" hidden>
			<a href="#" class="uk-icon-link uk-border-circle uk-background-primary uk-box-shadow-hover-medium uk-flex-inline uk-flex-center uk-flex-middle" uk-icon="icon: chevron-up; ratio: 2.2" uk-scroll></a>
		</div>
		<!-- Footer -->
		<footer id="footer-include"></footer>
	</body>
</html>
EOT


# vim: ts=4 sw=4 noet:
# kate: space-indent off; indent-width 4; mixed-indent off;
