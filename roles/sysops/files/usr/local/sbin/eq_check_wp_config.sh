#!/bin/bash
#
# eq_check_wp_config.sh [-v] [domain ...]
#
# Read-only check of each site's wp-config.php, for the problems that show
# up as errors or PHP warnings in site_snapshot.sh and other root scripts
# that read wp-config.php. Changes nothing.
#
#   1. DB_NAME, DB_USER, DB_PASSWORD read with eq_wp_config_get (as PHP
#      reads the file, without running it), as site_snapshot.sh,
#      eq_site_sftp_user, the console password reset and purge_site read
#      them. Reports values that cannot be read for certain (those scripts
#      skip the site) and names that break the name rule.
#   2. Constants defined more than once. PHP warns "Constant X already
#      defined" for the second one.
#   3. Console toggles (Plugin Editor, SSL for wp-admin) need a
#      define( 'NAME', true|false ) for DISALLOW_FILE_EDIT and FORCE_SSL_ADMIN.
#      Reports sites where the toggle will report an error.
#   4. Loads wp-config.php through wp-cli as the wp-config.php owner, the
#      same way the snapshot export does, and shows any PHP warnings,
#      notices or errors, and whether the database can be reached.
#
# With no domain, checks every site in /var/www. Only sites with problems
# are listed unless -v is given. Exit status is 1 if any site has a problem.
#
export PATH=/usr/bin:/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/sbin

SITES=/var/www
VERBOSE=0

if [[ $EUID -ne 0 ]]; then
	echo "You must be root" >&2
	exit 1
fi

if [ "$1" = "-v" ]; then
	VERBOSE=1
	shift
fi
if [ "$1" = "-h" ] || [ "$1" = "--help" ]; then
	sed -n '3,24p' "$0" | sed 's/^# \{0,1\}//'
	exit 0
fi

command -v wp >/dev/null 2>&1 || { echo "wp-cli not found" >&2; exit 1; }
GET=/usr/local/sbin/eq_wp_config_get
[ -x "$GET" ] || { echo "$GET not found" >&2; exit 1; }

check_site()
{
	local site=$1
	local my_wp=$SITES/$site/wordpress
	local config=$my_wp/wp-config.php
	local issues=()
	local line

	# Same test as check_is_wordpress in site_snapshot.sh
	if [ ! -d "$my_wp/wp-admin" ] || [ ! -d "$my_wp/wp-content" ] || [ ! -f "$config" ]; then
		[ $VERBOSE -eq 1 ] && echo "== $site: not a WordPress site, skipped"
		return 0
	fi

	# 1. Database settings, read as PHP reads them
	local key val impact
	local -A reported=()
	for key in DB_NAME DB_USER DB_PASSWORD; do
		case $key in
			DB_NAME)     impact="no nightly database backup, purge_site refuses" ;;
			DB_USER)     impact="SFTP password reset (console and chpass.sh), chcustown and purge_site refuse" ;;
			DB_PASSWORD) impact="purge_site refuses" ;;
		esac
		val=$("$GET" "$config" "$key" 2>&1 >/dev/null)
		if [ -n "$val" ]; then
			val=${val#eq_wp_config_get: }
			issues+=("${val#"$config": }")
			reported[$key]=1
			issues+=("    Effect: $impact")
			continue
		fi
		val=$("$GET" "$config" "$key" 2>/dev/null)
		if [ "$key" != DB_PASSWORD ] && [[ ! "$val" =~ ^[A-Za-z0-9_][A-Za-z0-9_-]*$ ]]; then
			issues+=("$key is '$val': only letters, digits, _ and - are allowed, not starting with -")
			issues+=("    Effect: $impact")
		fi
	done

	# 2. Constants defined more than once (secrets: line numbers only)
	local name lines l label
	while read -r name _ lines; do
		[ -n "$name" ] || continue
		# Already reported above with its effect
		[ -n "${reported[$name]}" ] && continue
		issues+=("$name is set more than once (lines $lines). If more than one runs, PHP warns \"already defined\" and keeps the first: remove the extra line (fine if they are in if/else):")
		if [[ "$name" =~ PASSWORD|KEY|SALT ]]; then
			issues+=("    (secret value, lines not shown)")
			continue
		fi
		for l in $(tr ',' '\n' <<< "$lines" | sort -nu); do
			issues+=("    $l:$(sed -n "${l}p" "$config")")
		done
	done < <("$GET" --duplicates "$config" 2>&1)

	# 3. Defines the console toggles cannot change (same match as
	#    set_wp_config_bool in eqpress-console-proxy.php). FORCE_SSL_LOGIN is
	#    deprecated in WordPress and optional for the console.
	for name in DISALLOW_FILE_EDIT FORCE_SSL_ADMIN; do
		if ! grep -qP "(?i:define)\s*\(\s*(['\"])$name\1\s*,\s*(?i:true|false)\s*[,)]" "$config"; then
			if [ "$name" = DISALLOW_FILE_EDIT ]; then label="Plugin and Theme Editor"; else label="Admin Over SSL"; fi
			issues+=("Console \"$label\" setting will fail: needs define( '$name', true ); or false. Found:")
			while IFS= read -r line; do issues+=("    $line"); done \
				< <(grep -n "$name" "$config" || echo "nothing (not set)")
		fi
	done

	# 4. Load wp-config.php as its owner, like the snapshot export does
	local owner root_flag="" out rc
	owner=$(stat -c %U "$config")
	[ "$owner" = "root" ] && root_flag="--allow-root"
	out=$(cd "$my_wp" && timeout 60 sudo -u "$owner" wp $root_flag db query 'SELECT 1' \
		--skip-column-names --path="$my_wp" 2>&1 >/dev/null)
	rc=$?
	# wp-cli loads wp-config.php as eval()'d code; its line numbers can be a
	# few lines off from the file, so say "near"
	while IFS= read -r line; do
		[ -n "$line" ] && issues+=("Loading wp-config.php (as $owner): $line")
	done < <(grep -E 'PHP (Warning|Notice|Deprecated|Fatal|Parse)|^Error|^Warning' <<< "$out" \
		| sed -E "s#in phar://[^ ]*Runner\.php\([0-9]+\) : eval\(\)'d code on line ([0-9]+)#in wp-config.php near line \1#")
	if [ $rc -ne 0 ]; then
		issues+=("wp-config.php fails to load or the database cannot be reached (wp-cli status $rc): no nightly database backup")
		# Show the output if none of it matched above
		grep -qE 'PHP |^Error|^Warning' <<< "$out" || while IFS= read -r line; do
			[ -n "$line" ] && issues+=("    $line")
		done <<< "$out"
	fi

	if [ ${#issues[@]} -gt 0 ]; then
		echo "== $site ($config)"
		printf '  %s\n' "${issues[@]}"
		echo
		return 1
	fi
	[ $VERBOSE -eq 1 ] && echo "== $site: ok"
	return 0
}

if [ $# -gt 0 ]; then
	list=("$@")
else
	list=()
	for d in "$SITES"/*/; do
		d=${d%/}
		list+=("${d##*/}")
	done
fi

checked=0
bad=0
for site in "${list[@]}"; do
	if [[ ! "$site" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || [ ! -d "$SITES/$site" ]; then
		echo "== $site: no such site" >&2
		bad=$((bad + 1))
		continue
	fi
	checked=$((checked + 1))
	check_site "$site" || bad=$((bad + 1))
done

echo "Checked $checked site(s), $bad with problems"
[ $bad -eq 0 ]
