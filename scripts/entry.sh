#!/bin/bash

cd "${STEAMAPPDIR}" || exit 1

#####################################
#                                   #
# Force an update if the env is set #
#                                   #
#####################################

if [ "${FORCESTEAMCLIENTSOUPDATE}" == "1" ] || [ "${FORCESTEAMCLIENTSOUPDATE,,}" == "true" ]; then
  echo "FORCESTEAMCLIENTSOUPDATE variable is set, updating steamclient.so in Zomboid's server"
  cp "${STEAMCMDDIR}/linux64/steamclient.so" "${STEAMAPPDIR}/linux64/steamclient.so"
  cp "${STEAMCMDDIR}/linux32/steamclient.so" "${STEAMAPPDIR}/steamclient.so"
fi

if [ "${FORCEUPDATE}" == "1" ] || [ "${FORCEUPDATE,,}" == "true" ]; then
  echo "FORCEUPDATE variable is set, so the server will be updated right now"
  # The public branch is not a beta: passing `-beta public` makes SteamCMD look for a
  # non existent beta, so the update silently does nothing and the server keeps running
  # the version baked into the image. This is the same condition the Dockerfile uses at
  # build time.
  if [ -z "${STEAMAPPBRANCH}" ] || [ "${STEAMAPPBRANCH}" == "public" ]; then
    STEAMAPPBRANCH_ARGS=()
  else
    STEAMAPPBRANCH_ARGS=(-beta "${STEAMAPPBRANCH}")
  fi
  UPDATED=false
  for attempt in 1 2 3; do
    if bash "${STEAMCMDDIR}/steamcmd.sh" +force_install_dir "${STEAMAPPDIR}" +login anonymous +app_update "${STEAMAPPID}" "${STEAMAPPBRANCH_ARGS[@]}" validate +quit; then
      UPDATED=true
      break
    fi
    if [ "${attempt}" != "3" ]; then
      echo "*** WARNING: server update failed (attempt ${attempt}/3), retrying in 10s... ***"
      sleep 10
    fi
  done
  if [ "${UPDATED}" != "true" ]; then
    # The update was explicitly requested: starting the old version silently would hide
    # a network or SteamCMD problem instead of letting the operator see it.
    echo "*** ERROR: FORCEUPDATE was set but the server update failed after 3 attempts, aborting ***"
    exit 1
  fi
fi


######################################
#                                    #
# Process the arguments in variables #
#                                    #
######################################
# Arguments are collected in an array so that every value is passed to the server as a
# single argument, no matter what characters it contains.
ARGS=()

# Set the server memory. Units are accepted (1024m=1Gig, 2048m=2Gig, 4096m=4Gig): Example: 1024m
if [ -n "${MIN_MEMORY}" ] && [ -n "${MAX_MEMORY}" ]; then
  ARGS+=("-Xms${MIN_MEMORY}" "-Xmx${MAX_MEMORY}")
elif [ -n "${MEMORY}" ]; then
  ARGS+=("-Xms${MEMORY}" "-Xmx${MEMORY}")
fi

# Option to perform a Soft Reset
if [ "${SOFTRESET}" == "1" ] || [ "${SOFTRESET,,}" == "true" ]; then
  ARGS+=("-Dsoftreset")
fi

# Project Zomboid reads the translation from the Java user.language property, which Java
# derives from LANG. That only selects the right folder when the ISO language code matches
# the folder name under media/lua/shared/Translate (ES, FR, DE...). Codes such as JP, KO,
# CN, CH, UA, NO, PTBR, ES_MX, ES_CL and AR need to be set explicitly.
if [ -n "${PZ_LANGUAGE}" ]; then
  PZ_LANGUAGE="${PZ_LANGUAGE^^}"
  if [[ ! "${PZ_LANGUAGE}" =~ ^[A-Z][A-Z_]*$ ]]; then
    echo "*** ERROR: PZ_LANGUAGE='${PZ_LANGUAGE}' is not a valid language code ***"
    exit 1
  fi
  if [ ! -d "${STEAMAPPDIR}/media/lua/shared/Translate/${PZ_LANGUAGE}" ]; then
    echo "*** WARNING: PZ_LANGUAGE='${PZ_LANGUAGE}' has no translation folder, the server will fall back to English ***"
  fi
  ARGS+=("-Duser.language=${PZ_LANGUAGE}")
fi

# End of Java arguments
ARGS+=("--")

# Runs a coop server instead of a dedicated server. Disables the default admin from being accessible.
# - Default: Disabled
if [ "${COOP}" == "1" ] || [ "${COOP,,}" == "true" ]; then
  ARGS+=("-coop")
fi

# Disables Steam integration on server.
# - Default: Enabled
if [ "${NOSTEAM}" == "1" ] || [ "${NOSTEAM,,}" == "true" ]; then
  ARGS+=("-nosteam")
fi

# Sets the path for the game data cache dir.
# - Default: ~/Zomboid
# - Example: /server/Zomboid/data
if [ -n "${CACHEDIR}" ]; then
  ARGS+=("-cachedir=${CACHEDIR}")
fi

# Option to control where mods are loaded from and the order. Any of the 3 keywords may be left out and may appear in any order.
# - Default: workshop,steam,mods
# - Example: mods,steam
if [ -n "${MODFOLDERS}" ]; then
  ARGS+=("-modfolders" "${MODFOLDERS}")
fi

# Launches the game in debug mode.
# - Default: Disabled
if [ "${DEBUG}" == "1" ] || [ "${DEBUG,,}" == "true" ]; then
  ARGS+=("-debug")
fi

# Option to set the admin username. Current admins will not be changed.
if [ -n "${ADMINUSERNAME}" ]; then
  ARGS+=("-adminusername" "${ADMINUSERNAME}")
fi

# Option to bypasses the enter-a-password prompt when creating a server.
# This option is mandatory the first startup or will be asked in console and startup will fail.
# Once is launched and data is created, then can be removed without problem.
# Is recommended to remove it, because the server logs the arguments in clear text, so Admin password will be sent to log in every startup.
if [ -n "${ADMINPASSWORD}" ]; then
  ARGS+=("-adminpassword" "${ADMINPASSWORD}")
fi

# Server password (Doesn't work)
#if [ -n "${PASSWORD}" ]; then
#  ARGS+=("-password" "${PASSWORD}")
#fi

# You can choose a different servername by using this option when starting the server.
if [ -n "${SERVERNAME}" ]; then
  ARGS+=("-servername" "${SERVERNAME}")
else
  # If not servername is set, use the default name in the next step
  SERVERNAME="servertest"
fi

# If preset is set, then the config file is generated when it doesn't exists or SERVERPRESETREPLACE is set to True.
if [ -n "${SERVERPRESET}" ]; then
  # If preset file doesn't exists then show an error and exit
  if [ ! -f "${STEAMAPPDIR}/media/lua/shared/Sandbox/${SERVERPRESET}.lua" ]; then
    echo "*** ERROR: the preset ${SERVERPRESET} doesn't exists. Please fix the configuration before start the server ***"
    exit 1
  # If SandboxVars files doesn't exists or replace is true, copy the file
  elif [ ! -f "${HOMEDIR}/Zomboid/Server/${SERVERNAME}_SandboxVars.lua" ] || [ "${SERVERPRESETREPLACE,,}" == "true" ]; then
    echo "*** INFO: New server will be created using the preset ${SERVERPRESET} ***"
    echo "*** Copying preset file from \"${STEAMAPPDIR}/media/lua/shared/Sandbox/${SERVERPRESET}.lua\" to \"${HOMEDIR}/Zomboid/Server/${SERVERNAME}_SandboxVars.lua\" ***"
    mkdir -p "${HOMEDIR}/Zomboid/Server/"
    cp -f "${STEAMAPPDIR}/media/lua/shared/Sandbox/${SERVERPRESET}.lua" "${HOMEDIR}/Zomboid/Server/${SERVERNAME}_SandboxVars.lua"
    sed -i "1s/return.*/SandboxVars = \{/" "${HOMEDIR}/Zomboid/Server/${SERVERNAME}_SandboxVars.lua"
    # Remove carriage return
    dos2unix "${HOMEDIR}/Zomboid/Server/${SERVERNAME}_SandboxVars.lua"
    # I have seen that the file is created in execution mode (755). Change the file mode for security reasons.
    chmod 644 "${HOMEDIR}/Zomboid/Server/${SERVERNAME}_SandboxVars.lua"
  fi
fi

# Option to handle multiple network cards. Example: 127.0.0.1
if [ -n "${IP}" ]; then
  ARGS+=("-ip" "${IP}")
fi

# Set the DefaultPort for the server. Example: 16261
if [ -n "${PORT}" ]; then
  ARGS+=("-port" "${PORT}")
fi

# Option to enable/disable VAC on Steam servers. On the server command-line use -steamvac true/false. In the server's INI file, use STEAMVAC=true/false.
if [ -n "${STEAMVAC}" ] && { [ "${STEAMVAC,,}" == "true" ] || [ "${STEAMVAC,,}" == "false" ]; }; then
  ARGS+=("-steamvac" "${STEAMVAC,,}")
fi

# Steam servers require two additional ports to function (I'm guessing they are both UDP ports, but you may need TCP as well).
# These are in addition to the DefaultPort= setting. These can be specified in two ways:
#  - In the server's INI file as SteamPort1= and SteamPort2=.
#  - Using STEAMPORT1 and STEAMPORT2 variables.
if [ -n "${STEAMPORT1}" ]; then
  ARGS+=("-steamport1" "${STEAMPORT1}")
fi
if [ -n "${STEAMPORT2}" ]; then
  ARGS+=("-steamport2" "${STEAMPORT2}")
fi

#############################################
#                                           #
# Server INI file settings                  #
#                                           #
#############################################

# The settings below live in the server INI file, which the server only creates on its
# first boot. Previously the sed commands silently did nothing on a fresh server (the
# file didn't exist yet), so these variables required a manual restart to take effect.
# Pre-creating an empty INI file fixes that: the server loads it on first boot, keeps
# the options set here and fills in every missing option with its default value.
SERVERINI="${HOMEDIR}/Zomboid/Server/${SERVERNAME}.ini"
if [ ! -f "${SERVERINI}" ]; then
  mkdir -p "${HOMEDIR}/Zomboid/Server/"
  touch "${SERVERINI}"
fi

# Escape the characters that are special in a sed replacement. Map names and mod-provided
# values reach sed, so `&` (whole match), `\` and the `|` delimiter have to be quoted.
escape_sed_replacement() {
  printf '%s' "$1" | sed 's/[&|\\]/\\&/g'
}

# Set an option in the server INI file: replace it when present, append it when missing.
set_ini_option() {
  local key="$1"
  local value="$2"

  if grep -q "^${key}=" "${SERVERINI}"; then
    value=$(escape_sed_replacement "$value")
    sed -i "s|^${key}=.*|${key}=${value}|" "${SERVERINI}"
  else
    printf '%s=%s\n' "$key" "$value" >> "${SERVERINI}"
  fi
}

if [ -n "${PASSWORD}" ]; then
  set_ini_option "Password" "${PASSWORD}"
fi

if [ -n "${RCONPASSWORD}" ]; then
  set_ini_option "RCONPassword" "${RCONPASSWORD}"
fi

# Shows the server on the in-game browser.
if [ "${PUBLIC}" == "1" ] || [ "${PUBLIC,,}" == "true" ]; then
  set_ini_option "Public" "true"
elif [ "${PUBLIC}" == "0" ] || [ "${PUBLIC,,}" == "false" ]; then
  set_ini_option "Public" "false"
fi

# Set the display name for the server.
if [ -n "${DISPLAYNAME}" ]; then
  set_ini_option "PublicName" "${DISPLAYNAME}"
fi

# Set the second UDP port used for direct connections (UDPPort INI setting, by default 16262).
# There is no command line argument for this port, so it can only be set through the INI file.
if [ -n "${UDPPORT}" ]; then
  set_ini_option "UDPPort" "${UDPPORT}"
fi

if [ "${SELF_MANAGED_MODS}" == "1" ] || [ "${SELF_MANAGED_MODS,,}" == "true" ]; then
  echo "*** INFO: SELF_MANAGED_MODS is set; leaving Mods and WorkshopItems untouched ***"
else
  if [ -n "${MOD_IDS}" ]; then
    echo "*** INFO: Found Mods including ${MOD_IDS} ***"
    set_ini_option "Mods" "${MOD_IDS}"
  else
    echo "*** INFO: Mod IDs is empty, clearing configuration ***"
    set_ini_option "Mods" ""
  fi

  if [ -n "${WORKSHOP_IDS}" ]; then
    echo "*** INFO: Found Workshop IDs including ${WORKSHOP_IDS} ***"
    set_ini_option "WorkshopItems" "${WORKSHOP_IDS}"
  else
    echo "*** INFO: Workshop IDs is empty, clearing configuration ***"
    set_ini_option "WorkshopItems" ""
  fi
fi

# Fixes EOL in script file for good measure
sed -i 's/\r$//' /server/scripts/search_folder.sh
# Check 'search_folder.sh' script for details
# Workshop content lives under the game's app id (108600), not under STEAMAPPID, which is
# the dedicated server app (380870).
WORKSHOP_CONTENT_DIR="${STEAMAPPDIR}/steamapps/workshop/content/108600"
MAPS_FILE="${HOMEDIR}/maps.txt"
SPAWNREGIONS_FILE="${HOMEDIR}/Zomboid/Server/${SERVERNAME}_spawnregions.lua"

if [ -d "${WORKSHOP_CONTENT_DIR}" ]; then

  # Run the script as a child process instead of sourcing it: it ends with `exit 1` when
  # the folder is not a directory, and while sourced that exit tears down this entrypoint
  # (and with it the container) before the server is ever started.
  # The script only ever appends to the file, so drop any leftover from a previous run.
  map_list=""
  rm -f "${MAPS_FILE}"
  bash /server/scripts/search_folder.sh "${WORKSHOP_CONTENT_DIR}"

  # The file is only written when at least one of the installed mods ships maps, which is
  # not the case for most mod sets. Reading it unconditionally printed two errors
  # ("No such file or directory") on every single start.
  if [ -f "${MAPS_FILE}" ]; then
    map_list=$(<"${MAPS_FILE}")
    rm -f "${MAPS_FILE}"
  fi

  if [ -n "${map_list}" ]; then
    echo "*** INFO: Added maps including ${map_list} ***"
    # A `sed` substitution can only rewrite an already existing Map= line. On a brand new
    # server the INI is still empty at this point, so the maps were silently dropped and
    # only showed up after an extra restart. set_ini_option appends it when missing.
    # Merge the detected maps into the Map= line instead of rebuilding it from the scan.
    # Rebuilding threw away every manual edit on each start: a map folder shipped by two
    # mod folders (a map plus its patch mod, or a B41 and a B42 copy inside one workshop
    # item) landed in the line twice, e.g. "Map=AZSpawn;AZSpawn;Muldraugh, KY"; map folders
    # the scan cannot see (a mod that is not laid out as mods/<mod>/media/maps) were
    # dropped; and the load order the admin chose was replaced by the order the folders
    # happen to be read in.
    BASE_MAP="Muldraugh, KY"
    current_maps=""
    if [ -f "${SERVERINI}" ] && grep -q "^Map=" "${SERVERINI}"; then
      current_maps="$(grep -m1 "^Map=" "${SERVERINI}" | cut -d "=" -f2-)"
    fi

    merged_maps=""
    add_map() {
      [ -z "${1}" ] && return
      [ "${1}" == "${BASE_MAP}" ] && return
      case ";${merged_maps}" in *";${1};"*) return;; esac
      merged_maps+="${1};"
    }

    # What the INI already lists keeps its place, anything newly found is appended after
    # it, and the base map stays last where the game expects it.
    IFS=";" read -ra current_entries <<< "${current_maps}"
    for entry in "${current_entries[@]}"; do
      add_map "${entry}"
    done
    IFS=";" read -ra found_entries <<< "${map_list}"
    for entry in "${found_entries[@]}"; do
      add_map "${entry}"
    done

    set_ini_option "Map" "${merged_maps}${BASE_MAP}"

    # Checks which added maps have spawnpoints.lua files and adds them to the spawnregions file if they aren't already added
    # The server writes the spawnregions file itself on its first run, so it may not be
    # there yet. Editing it unconditionally failed with an error on every new server.
    if [ -f "${SPAWNREGIONS_FILE}" ]; then
      IFS=";" read -ra strings <<< "$map_list"
      for string in "${strings[@]}"; do
          [ -z "${string}" ] && continue
          # Match the file field literally instead of the bare map name: a loose match can
          # mistake "Map" for "Map2", and a regex match breaks on names with dots or
          # brackets.
          if ! grep -Fq "media/maps/${string}/spawnpoints.lua" "${SPAWNREGIONS_FILE}"; then
            if [ -e "${STEAMAPPDIR}/media/maps/$string/spawnpoints.lua" ]; then
              result="{ name = \"$string\", file = \"media/maps/$string/spawnpoints.lua\" },"
              result=$(escape_sed_replacement "$result")
              sed -i "/function SpawnRegions()/,/return {/ {    /return {/ a\
              \\\t\t$result
              }" "${SPAWNREGIONS_FILE}"
            fi
          fi
      done
    else
      echo "*** INFO: The spawn regions file does not exist yet, the spawn points of the new maps will be added on the next start ***"
    fi
  fi
fi

# The server picks its language from LANG, but a locale that was never generated in the
# image is silently ignored by glibc, so the language change looks like it did nothing.
# Warn about it instead, pointing at the build argument that generates extra locales.
if [ -n "${LANG}" ] && ! locale -a 2>/dev/null | sed -E 's/\.utf-?8$/.utf8/I' | grep -Fxiq "$(printf '%s' "${LANG}" | sed -E 's/\.utf-?8$/.utf8/I')"; then
  echo "*** WARNING: the locale ${LANG} is not generated in this image, so the server will fall back to the default one. Rebuild the image with --build-arg EXTRA_LOCALES=\"${LANG}\" to add it ***"
fi

# Fix to a bug in start-server.sh that causes to no preload a library:
# ERROR: ld.so: object 'libjsig.so' from LD_PRELOAD cannot be preloaded (cannot open shared object file): ignored.
export LD_LIBRARY_PATH="${STEAMAPPDIR}/jre64/lib:${LD_LIBRARY_PATH}"

## Fix the permissions in the data and workshop folders
# Create both roots first: a fresh container has no steamapps/workshop directory yet. The
# recursive chown is kept on purpose even when the root already belongs to steam, because
# a mod added from outside can be owned by another user while the root is correct.
mkdir -p "${STEAMAPPDIR}/steamapps/workshop" "${HOMEDIR}/Zomboid"
chown -R "${USER}:${USER}" "${STEAMAPPDIR}/steamapps/workshop" "${HOMEDIR}/Zomboid"
# When binding a host folder with Docker to the container, the resulting folder has these permissions "d---" (i.e. NO `rwx`) 
# which will cause runtime issues after launching the server.
# Fix it the adding back `rwx` permissions for the file owner (steam user)
chmod 755 "${HOMEDIR}/Zomboid"

#############################################
#                                           #
# Graceful shutdown                         #
#                                           #
#############################################

# Docker delivers SIGTERM to PID 1 only (this script) and never to the rest of the
# process tree, and bash does not relay signals to its children. Previously the server
# was launched as a plain foreground child, so the JVM never learned that a shutdown was
# happening: `docker compose stop`, `docker compose down` and Ctrl+C all ended in a
# SIGKILL after the grace period, losing every unsaved world change.
#
# The server reads console commands from stdin, and its `quit` command saves the world
# and exits. So stdin is wired to a FIFO that this script keeps open, and a SIGTERM
# handler writes `quit` into it and waits for the server to finish saving.
#
# NOTE: saving a large world can take well over Docker's default 10s grace period, so
# `stop_grace_period` is raised in docker-compose.yml to match.
SERVER_CONSOLE="/tmp/pz-console"
rm -f "${SERVER_CONSOLE}"
mkfifo "${SERVER_CONSOLE}"

# Open the FIFO read-write and hold it for the lifetime of this script. Without a writer
# held open, the server would read EOF on stdin as soon as it started and stop accepting
# console commands.
exec {CONSOLE_FD}<>"${SERVER_CONSOLE}"

shutdown_server() {
  # A second signal while the world is still saving must not restart the handler.
  if [ -n "${SHUTDOWN_STARTED}" ]; then
    return
  fi
  SHUTDOWN_STARTED=1

  echo "*** INFO: Shutdown signal received, sending 'quit' to the server console to save the world ***"
  printf 'quit\n' >&"${CONSOLE_FD}"

  # Block until the server has written everything out and exited on its own.
  #
  # `wait` also returns 128+signal when *it* gets interrupted by a further signal, which
  # is indistinguishable by status alone from the server having been killed. Retrying
  # while the process is still alive is what keeps an impatient second Ctrl+C from
  # abandoning a save that is still in progress. Once `wait` reaps the server the PID is
  # gone, so `kill -0` fails and the loop ends.
  while true; do
    wait "${SERVER_PID}"
    SHUTDOWN_EXIT=$?
    if [ "${SHUTDOWN_EXIT}" -le 128 ] || ! kill -0 "${SERVER_PID}" 2>/dev/null; then
      break
    fi
    echo "*** INFO: Still saving, waiting for the server to finish ***"
  done
  echo "*** INFO: Server stopped cleanly with exit code ${SHUTDOWN_EXIT} ***"
}

# `su -c` hands its argument to a shell, which parses it a second time and splits every
# value on whitespace. `runuser -u ... --` execs the command directly instead, so each
# element of ARGS reaches the server as one argument. It also keeps the environment (and
# so LANG and LD_LIBRARY_PATH, exported above) instead of resetting it like `su -` does.
#
# The redirection below is opened by this shell (still root) before privileges are
# dropped, so the server inherits an already-open descriptor and the FIFO's ownership is
# irrelevant.
export LANG
cd "${STEAMAPPDIR}" || exit 1

# Until the server PID exists the real handler cannot wait for it, but a signal in that
# small window must not kill this script and leave an orphaned server behind. Park the
# request in a flag and shut the server down as soon as it has been started.
SERVER_PID=""
SHUTDOWN_REQUESTED=0
pre_launch_shutdown() {
  SHUTDOWN_REQUESTED=1
}
trap pre_launch_shutdown TERM INT

runuser -u steam -- ./start-server.sh "${ARGS[@]}" <"${SERVER_CONSOLE}" &
SERVER_PID=$!

# Installed only once the PID is known, so the handler can never reference an unset PID.
trap shutdown_server TERM INT

if [ "${SHUTDOWN_REQUESTED}" == "1" ]; then
  shutdown_server
fi

wait "${SERVER_PID}"
SERVER_EXIT=$?

# If the handler ran, it already waited for the server's real exit status. The `wait`
# above only reports 128+signal in that case, or an error if the handler reaped first.
if [ -n "${SHUTDOWN_STARTED}" ]; then
  SERVER_EXIT=${SHUTDOWN_EXIT:-0}
fi

rm -f "${SERVER_CONSOLE}"
exit "${SERVER_EXIT}"
