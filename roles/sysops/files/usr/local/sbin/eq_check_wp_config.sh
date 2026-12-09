#!/bin/bash
#
# eq_check_wp_config.sh [-v] [domain ...]
#
# Read-only check of each site's wp-config.php, for the problems that show
# up as errors or PHP warnings in site_snapshot.sh and other root scripts
# that read wp-config.php. Changes nothing.
#
#   1. DB_NAME, DB_USER, DB_PASSWORD read with eq_wp_config_get (as PHP
#      reads the file, without running it). Reports values that cannot be
#      read for certain, names that break the name rule, and sites where the
#      older parsers read something different:
#        grep/split parser: site_snapshot.sh (DB_NAME), eq_site_sftp_user and
#                           monit_console_reset_password.sh (DB_USER)
#        purge_site regex:  DB_NAME, DB_USER, DB_PASSWORD (no values shown)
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
	sed -n '3,26p' "$0" | sed 's/^# \{0,1\}//'
	exit 0
fi

command -v wp >/dev/null 2>&1 || { echo "wp-cli not found" >&2; exit 1; }
GET=/usr/local/sbin/eq_wp_config_get
[ -x "$GET" ] || { echo "$GET not found" >&2; exit 1; }

# The parsers the root scripts used before eq_wp_config_get, to show which
# sites they read differently.
old_split_parser()
{
	local info
	info=($(grep "$2" "$1" | tr "'" '\n'))
	printf '%s' "${info[3]}"
}

old_purge_parser()
{
	php -r '$c = file_get_contents($argv[1]); $k = $argv[2];
		if (preg_match("/define\s*\(\s*[\x27\"]{$k}[\x27\"]\s*,\s*[\x27\"]([^\x27\"]+)[\x27\"]\s*\)/", $c, $m)) echo $m[1];' -- "$1" "$2" 2>/dev/null
}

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
	local key val err old
	for key in DB_NAME DB_USER DB_PASSWORD; do
		val=$("$GET" "$config" "$key" 2>&1 >/dev/null)
		if [ -n "$val" ]; then
			issues+=("$key cannot be read for certain, scripts will skip this site: ${val#eq_wp_config_get: }")
			continue
		fi
		val=$("$GET" "$config" "$key" 2>/dev/null)
		if [ "$key" != DB_PASSWORD ]; then
			if [[ ! "$val" =~ ^[A-Za-z0-9_][A-Za-z0-9_-]*$ ]]; then
				issues+=("$key is [$val], not a plain name (letters, digits, _ and -, not starting with -)")
			fi
			old=$(old_split_parser "$config" "$key")
			if [ "$old" != "$val" ]; then
				if [ "$key" = DB_NAME ]; then
					issues+=("DB_NAME is [$val] but site_snapshot.sh (old parser) reads [$old]")
				else
					issues+=("DB_USER is [$val] but eq_site_sftp_user/console reset (old parser) read [$old]")
				fi
			fi
		fi
		old=$(old_purge_parser "$config" "$key")
		if [ "$old" != "$val" ]; then
			if [ "$key" = DB_PASSWORD ]; then
				issues+=("DB_PASSWORD: purge_site (old parser) reads a different value")
			else
				issues+=("$key is [$val] but purge_site (old parser) reads [$old]")
			fi
		fi
	done

	# 2. Constants defined more than once (secrets: line numbers only)
	local name lines l
	while read -r name _ lines; do
		[ -n "$name" ] || continue
		issues+=("$name defined more than once (lines $lines):")
		if [[ "$name" =~ PASSWORD|KEY|SALT ]]; then
			continue
		fi
		for l in ${lines//,/ }; do
			issues+=("    $l:$(sed -n "${l}p" "$config")")
		done
	done < <("$GET" --duplicates "$config" 2>&1)

	# 3. Defines the console toggles cannot change (same match as
	#    set_wp_config_bool in eqpress-console-proxy.php). FORCE_SSL_LOGIN is
	#    deprecated in WordPress and optional for the console.
	for name in DISALLOW_FILE_EDIT FORCE_SSL_ADMIN; do
		if ! grep -qP "(?i:define)\s*\(\s*(['\"])$name\1\s*,\s*(?i:true|false)\s*[,)]" "$config"; then
			issues+=("console: no define( '$name', true|false ), its console toggle will report an error:")
			while IFS= read -r line; do issues+=("    $line"); done \
				< <(grep -n "$name" "$config")
		fi
	done

	# 4. Load wp-config.php as its owner, like the snapshot export does
	local owner root_flag="" out rc
	owner=$(stat -c %U "$config")
	[ "$owner" = "root" ] && root_flag="--allow-root"
	out=$(cd "$my_wp" && timeout 60 sudo -u "$owner" wp $root_flag db query 'SELECT 1' \
		--skip-column-names --path="$my_wp" 2>&1 >/dev/null)
	rc=$?
	while IFS= read -r line; do
		[ -n "$line" ] && issues+=("wp-cli (as $owner): $line")
	done < <(grep -E 'PHP (Warning|Notice|Deprecated|Fatal|Parse)|^Error|^Warning' <<< "$out")
	if [ $rc -ne 0 ]; then
		issues+=("wp-cli (as $owner) exited with status $rc; database export would fail")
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
