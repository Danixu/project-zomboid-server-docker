#!/bin/bash

# Builds and publishes the base Project Zomboid server images and, on top of each one,
# the matching manager image.

DOCKER_IMAGE="danixu86/project-zomboid-dedicated-server"
# The game's Steam app id: its news feed is where the version announcements are read from.
STEAM_GAME_APPID=108600
BUILD_UNSTABLE_VERSIONS=true
# The manager is published as a second image built on top of every base image that is
# pushed. Its Dockerfile takes the base tag as a build argument, so it always ships the
# very same server version as the tag it is published under.
#
# The manager source is pinned to its latest GitHub release, and the release tag is part
# of the image tag: 42.22.2-release-manager-v20261204. That makes the published tag itself
# the state: if the tag exists, that base + manager release combination is already out, so
# no local persistence is needed. Pre-releases and drafts are ignored.
MANAGER_REPO="Danixu/project-zomboid-manager"
MANAGER_REPO_URL="https://github.com/${MANAGER_REPO}.git"
MANAGER_RELEASES_API="https://api.github.com/repos/${MANAGER_REPO}/releases/latest"
MANAGER_RELEASE_TAG=""
# Build even when the detected server version is not newer than the published image. The
# image is only rebuilt when Project Zomboid itself gets a new version, so a change to the
# Dockerfile or to the scripts never reaches Docker Hub on its own. The result is published
# as a new revision of the current version, never on top of the existing tag.
FORCE_BUILD="${FORCE_BUILD:-false}"

SCRIPT_DIR=$( cd -- "$( dirname -- "${BASH_SOURCE[0]}" )" &> /dev/null && pwd )
cd "${SCRIPT_DIR}/../"

for dependency in curl jq git docker; do
  if ! command -v "${dependency}" >/dev/null 2>&1; then
    echo "*** ERROR: ${dependency} is required but was not found in PATH ***" >&2
    exit 1
  fi
done

###########################################
##
## Function to compare two version numbers
##
## Return:
##   1: First version is higher
##  -1: Second version is higher
##   0: Both versions are equal
##
function versionCompare(){
  A_LENGTH=`echo -n $1|sed 's/[^\.]*//g'|wc -m`
  B_LENGTH=`echo -n $2|sed 's/[^\.]*//g'|wc -m`

  REVERSE=0
  A=""
  B=""

  if [ ${B_LENGTH} -gt ${A_LENGTH} ]; then
    A=$2
    B=$1
    REVERSE=1
  else
    A=$1
    B=$2
  fi

  CURRENT=1
  A_NUM=`echo -n $A|cut -d "." -f${CURRENT}`

  while [ "${A_NUM}" != "" ]; do
    B_NUM=`echo -n $B|cut -d "." -f${CURRENT}`

    if [ "$B_NUM" == "" ] || [ $A_NUM -gt $B_NUM ]; then
      if [ $REVERSE == 1 ]; then echo -1; else echo 1; fi
      return 0;
    elif [ $B_NUM -gt $A_NUM ]; then
      if [ $REVERSE == 1 ]; then echo 1; else echo -1; fi
      return 0;
    fi

    CURRENT=$((${CURRENT} + 1))
    A_NUM=`echo -n $A|cut -d "." -f${CURRENT}`
  done
  echo 0
}

###########################################
##
## Reading the published tags
##
## The Docker Hub API caps page_size, so every "next" page is followed until the list is
## complete. Reading only the first page could miss an existing revision and make the
## script publish on top of a tag someone has pinned.
##
## A failed lookup is fatal: publishing with an incomplete tag list is exactly what would
## overwrite an existing tag.
###########################################
function fetch_published_tags(){
  local url="https://registry.hub.docker.com/v2/repositories/${DOCKER_IMAGE}/tags?page_size=100"
  local response

  while [ -n "${url}" ] && [ "${url}" != "null" ]; do
    if ! response=$(curl -fsSL --retry 3 --retry-delay 5 "${url}"); then
      return 1
    fi
    if ! echo "${response}" | jq -e '.results | type == "array"' >/dev/null 2>&1; then
      return 1
    fi
    echo "${response}" | jq -r '.results[].name'
    if ! url=$(echo "${response}" | jq -r 'if .next == null then "" else .next end'); then
      return 1
    fi
  done
}

# Prints the highest version published in a track ("release" or "unstable"), or nothing
# when the track has no tags yet. Only base image tags are considered: manager tags
# ("<tag>-manager-<release>") share the version but must not affect the revision counter.
function latest_published_version(){
  local branch="$1"
  local tag version highest=""

  for tag in ${LATEST_IMAGES}; do
    case "${tag}" in
      *-"${branch}"|*-"${branch}"-[0-9]*) version="${tag%-"${branch}"*}" ;;
      *) continue ;;
    esac
    if [ -z "${highest}" ] || [ "$(versionCompare "${highest}" "${version}")" == "-1" ]; then
      highest="${version}"
    fi
  done
  echo "${highest}"
}

# Prints the newest published base tag for a track, revision included
# (42.22.2-release-2), or nothing when the track has no tags yet.
function newest_published_tag(){
  printf '%s\n' ${LATEST_IMAGES} | grep -E -- "-$1(-[0-9]+)?$" | sort -V | tail -n1
}

# Prints the next free tag for a version and track: the version tag itself, or the next
# revision (42.22.2-release-2, -3...) when it is already published.
function next_revision_tag(){
  local version="$1"
  local branch="$2"
  local tag="${version}-${branch}"
  local revision

  if echo "${LATEST_IMAGES}" | grep -Fxq "${tag}"; then
    revision=2
    while echo "${LATEST_IMAGES}" | grep -Fxq "${version}-${branch}-${revision}"; do
      revision=$((revision + 1))
    done
    tag="${version}-${branch}-${revision}"
  fi
  echo "${tag}"
}

###########################################
##
## Resolving the manager release
##
## The latest stable release is read from GitHub and cached for the run. The source is
## cloned from that release tag, not from the branch, so the image contains exactly the
## published release.
##
## A failed lookup is fatal for the manager step: building an image with an unknown
## release could publish something that does not match its tag. Pre-releases and drafts
## are ignored because /releases/latest only returns a published stable release.
###########################################
function load_manager_release(){
  local response
  local auth=()

  if [ -n "${MANAGER_RELEASE_TAG}" ]; then
    return 0
  fi
  if [ -n "${GITHUB_TOKEN:-}" ]; then
    auth=(-H "Authorization: Bearer ${GITHUB_TOKEN}")
  fi
  if ! response=$(curl -fsSL --retry 3 --retry-delay 5 "${auth[@]}" \
       -H "Accept: application/vnd.github+json" "${MANAGER_RELEASES_API}"); then
    return 1
  fi
  if ! echo "${response}" | jq -e '(.tag_name | type == "string" and length > 0)
       and (.draft == false) and (.prerelease == false)' >/dev/null 2>&1; then
    return 1
  fi
  MANAGER_RELEASE_TAG=$(echo "${response}" | jq -r '.tag_name')
}

# Prints the image tag for a base tag and the loaded manager release:
# 42.22.2-release -> 42.22.2-release-manager-v20261204.
# Release names can contain characters Docker tags do not allow (for example "/" in
# "release/1.4.0"), so the component is sanitised and shortened before use.
function manager_image_tag(){
  local base_tag="$1"
  local release="${MANAGER_RELEASE_TAG}"
  local slug

  if [ -z "${release}" ]; then
    echo "*** ERROR: the manager release was not loaded before building its tag ***" >&2
    return 1
  fi
  slug=$(printf '%s' "${release}" | sed -E 's/[^A-Za-z0-9_.-]+/-/g; s/^[._-]+//; s/[-._]+$//')
  slug=${slug:0:40}
  if [ -z "${slug}" ]; then
    echo "*** ERROR: manager release '${release}' cannot be used in a Docker tag ***" >&2
    return 1
  fi
  echo "${base_tag}-manager-${slug}"
}

###########################################
##
## Building and pushing the manager image
##
## Usage: publish_manager_image <base tag> [moving tag...]
##
## The manager image is built from the latest project-zomboid-manager release on top of
## the base image tag that was just published, and receives the base tag plus "-manager-"
## and the release tag (42.22.2-release -> 42.22.2-release-manager-v20261204). Any extra
## tag is pushed too, so the moving tags (latest-release-manager...) keep pointing at the
## newest build.
##
## Every failure aborts the run: the manager image must never be advertised as published
## when its base, its build or any of its pushes failed.
###########################################
function publish_manager_image(){
  local base_tag="$1"
  shift
  local manager_tag
  local manager_dir
  local tag
  local build_tags=()

  if ! load_manager_release; then
    echo -e "\n\n*** ERROR: could not read the latest manager release from GitHub (${MANAGER_REPO}) ***\n\n"
    return 1
  fi
  if ! manager_tag=$(manager_image_tag "${base_tag}"); then
    return 1
  fi

  manager_dir=$(mktemp -d)
  echo -e "\n\nBuilding the manager image ${DOCKER_IMAGE}:${manager_tag} (release ${MANAGER_RELEASE_TAG}) on top of ${DOCKER_IMAGE}:${base_tag}..."

  if ! git clone --depth 1 --branch "${MANAGER_RELEASE_TAG}" "${MANAGER_REPO_URL}" "${manager_dir}"; then
    echo -e "\n\n*** ERROR: could not clone ${MANAGER_REPO_URL} release ${MANAGER_RELEASE_TAG} ***\n\n"
    rm -rf "${manager_dir}"
    return 1
  fi
  echo "Manager source: $(git -C "${manager_dir}" rev-parse HEAD)"

  build_tags+=(-t "${DOCKER_IMAGE}:${manager_tag}")
  for tag in "$@"; do
    build_tags+=(-t "${DOCKER_IMAGE}:${tag}")
  done

  if ! docker build --compress --no-cache --network=host \
       --build-arg PZ_BASE_IMAGE="${DOCKER_IMAGE}" \
       --build-arg PZ_BASE_TAG="${base_tag}" \
       "${build_tags[@]}" \
       "${manager_dir}"; then
    echo -e "\n\n*** ERROR: the manager image build failed for ${base_tag} ***\n\n"
    rm -rf "${manager_dir}"
    return 1
  fi
  rm -rf "${manager_dir}"

  docker push "${DOCKER_IMAGE}:${manager_tag}" || return 1
  for tag in "$@"; do
    docker push "${DOCKER_IMAGE}:${tag}" || return 1
  done
}

# Publishes the manager image for the newest published base tag of a track when the
# combination with the latest manager release is missing. The published tag is the state,
# so this also retries a failed build or push, and picks up a new manager release even
# when the base image has not changed.
function ensure_manager_image(){
  local branch="$1"
  shift
  local base_tag expected_tag

  base_tag=$(newest_published_tag "${branch}")
  if [ -z "${base_tag}" ]; then
    return 0
  fi
  if ! load_manager_release; then
    echo -e "\n\n*** ERROR: could not read the latest manager release from GitHub (${MANAGER_REPO}) ***\n\n"
    return 1
  fi
  if ! expected_tag=$(manager_image_tag "${base_tag}"); then
    return 1
  fi
  if echo "${ALL_TAGS}" | grep -Fxq "${expected_tag}"; then
    return 0
  fi

  echo -e "\n\nManager image ${DOCKER_IMAGE}:${expected_tag} is missing. Publishing it...\n"
  publish_manager_image "${base_tag}" "$@" || return 1
}

##########################################
##                                      ##
## Checking the latest built version    ##
##                                      ##
##########################################
if ! ALL_TAGS=$(fetch_published_tags); then
  echo -e "\n\n*** ERROR: could not read the published tags from Docker Hub (${DOCKER_IMAGE}) ***"
  echo -e "*** Publishing on an incomplete list could overwrite an existing tag, so the run stops here. ***\n\n"
  exit 1
fi

# Only base image tags are kept, without quotes: the manager tags share the version but
# must not count as published server builds.
LATEST_IMAGES=$(printf '%s\n' "${ALL_TAGS}" | grep -E '^[0-9]+\.[0-9]+(\.[0-9]+)?-(release|unstable)(-[0-9]+)?$' | sort)
LATEST_IMAGE_STABLE_VERSION=$(latest_published_version release)
LATEST_IMAGE_UNSTABLE_VERSION=$(latest_published_version unstable)
echo "Latest docker images version:"
echo -e "\tRELEASE: ${LATEST_IMAGE_STABLE_VERSION}"
echo -e "\tUNSTABLE: ${LATEST_IMAGE_UNSTABLE_VERSION}"

##########################################
##                                      ##
## Checking if the images are outdated  ##
##                                      ##
##########################################
# The images are only rebuilt for a new server version, so a change to what goes into them
# (the Dockerfile or the scripts it copies) was never published on its own and had to be
# pushed out by hand with FORCE_BUILD. Compare the last change to those files with the date
# of the published tag instead, and rebuild whenever the code is newer than the image.
#
# --first-parent dates a merged pull request by when it landed on the branch, not by when
# its commits were written, which can be days earlier than the image it has to beat.
# This needs the full history, hence `fetch-depth: 0` in the workflow: in a shallow clone
# the only commit looks like it touched every file, and every run would rebuild.
IMAGE_SOURCES="Dockerfile scripts/entry.sh scripts/search_folder.sh"
LAST_SOURCE_CHANGE=$(git log -1 --first-parent --format=%ct -- ${IMAGE_SOURCES} 2>/dev/null)

# Prints true when the given tag was published before the last change to the image sources.
# Any missing piece of data answers false: a failed lookup must never turn into a rebuild on
# every single run.
image_is_outdated() {
  local published published_ts
  published=$(curl -fsSL --retry 3 --retry-delay 5 "https://registry.hub.docker.com/v2/repositories/${DOCKER_IMAGE}/tags/$1" 2>/dev/null | jq -r '.last_updated // empty' 2>/dev/null)
  published_ts=$(date -d "${published}" +%s 2>/dev/null)
  if [ -z "${published}" ] || [ -z "${published_ts}" ] || [ -z "${LAST_SOURCE_CHANGE}" ]; then
    echo false
  elif [ "${LAST_SOURCE_CHANGE}" -gt "${published_ts}" ]; then
    echo true
  else
    echo false
  fi
}

STABLE_OUTDATED=$(image_is_outdated latest-release)
UNSTABLE_OUTDATED=$(image_is_outdated latest-unstable)
echo -e "\n\nLast change to the image sources: $(date -u -d "@${LAST_SOURCE_CHANGE:-0}" '+%Y-%m-%d %H:%M UTC')"
echo -e "\tRELEASE image outdated: ${STABLE_OUTDATED}"
echo -e "\tUNSTABLE image outdated: ${UNSTABLE_OUTDATED}"

##############################################
##                                          ##
## Checking the latest version on Steam     ##
##                                          ##
##############################################
# This used to scrape the blog and the forum. Both stopped yielding a version: they
# answer 403 to the runner now, and the markup they were parsed with had changed before
# that. Steam's news feed carries the same announcements through a documented API that
# needs no key and no scraping, so it is read instead.
#
# The titles carry the version in the shape the matching below already expected
# ("42.22.2 STABLE Released", "Build 42.21 Unstable Released"), so a version is still a
# number immediately followed by a keyword, and the highest match wins. Items from the
# other feeds Steam mixes in (press coverage, translations) carry no version and drop out
# on their own.
STEAM_NEWS_URL="https://api.steampowered.com/ISteamNews/GetNewsForApp/v2/?appid=${STEAM_GAME_APPID}&count=30&maxlength=1"

# Keywords that mark a title as announcing a stable or a beta build. PRE-RELEASE is what
# the beta track has been called since Build 42; BETA, UNSTABLE and IWBUMS are its earlier
# names and stay so older announcements keep matching.
STABLE_TITLES="STABLE"
UNSTABLE_TITLES="BETA|HOTFIX|UNSTABLE|IWBUMS|PRE-RELEASE"

NEWS_TITLES=$(curl -fsSL --retry 3 --retry-delay 5 "${STEAM_NEWS_URL}" 2>/dev/null | jq -r '.appnews.newsitems[]?.title' 2>/dev/null)

LATEST_STEAM_STABLE_VERSIONS=$(echo "${NEWS_TITLES}" | \
grep -oPi "[0-9]{2,3}\.[0-9]{1,2}(\.[0-9]{1,2})? ($STABLE_TITLES)" | \
grep -oE "[0-9]+\.[0-9]+\.[0-9]+|[0-9]+\.[0-9]+" | sort | uniq)
LATEST_STEAM_UNSTABLE_VERSIONS=$(echo "${NEWS_TITLES}" | \
grep -oPi "[0-9]{2,3}\.[0-9]{1,2}(\.[0-9]{1,2})? ($UNSTABLE_TITLES)" | \
grep -oE "[0-9]+\.[0-9]+\.[0-9]+|[0-9]+\.[0-9]+" | sort | uniq)

# The feed is not ordered by version and one title can announce several builds at once
# ("42.20.4 STABLE & 42.19.2 UNSTABLE & 41.78.21 LEGACY Hotfixes"), so every match is
# compared and the highest kept.
LATEST_STABLE_VERSION=0.0.0
for version in $LATEST_STEAM_STABLE_VERSIONS; do
  COMPARE_VERSION=$(versionCompare "${LATEST_STABLE_VERSION}" "${version}")
  if [ "${COMPARE_VERSION}" == -1 ]; then
    LATEST_STABLE_VERSION=$version
  fi
done
LATEST_UNSTABLE_VERSION=0.0.0
for version in $LATEST_STEAM_UNSTABLE_VERSIONS; do
  COMPARE_VERSION=$(versionCompare "${LATEST_UNSTABLE_VERSION}" "${version}")
  if [ "${COMPARE_VERSION}" == -1 ]; then
    LATEST_UNSTABLE_VERSION=$version
  fi
done

echo -e "\n\nDetected latest versions (Steam news):"
echo -e "\tRELEASE: ${LATEST_STABLE_VERSION}"
echo -e "\tUNSTABLE: ${LATEST_UNSTABLE_VERSION}"

##################################
##                              ##
## Building the required images ##
##                              ##
##################################

# The stable version comes from a single source now, and that source has broken before
# without anything noticing: the detection falls back to the 0.0.0 it was initialised
# with, every version comparison below then reads "the server is older than what we
# published", and the run ends green having built nothing.
#
# There is no legitimate reason for this value to be absent here, so stop at the point
# where it is produced rather than letting it travel.
if [ -z "${LATEST_STABLE_VERSION}" ] || [ "${LATEST_STABLE_VERSION}" == "0.0.0" ]; then
  echo -e "\n\n*** ERROR: no stable version could be read from the Steam news feed (app ${STEAM_GAME_APPID}) ***"
  echo -e "*** Either the feed is unreachable or the announcement titles no longer carry a version number. Nothing can be published until it is fixed. ***\n\n"
  exit 1
fi

if [ "${BUILD_UNSTABLE_VERSIONS}" == "true" ]; then
  echo -e "\n\n****************************************************************************"
  echo "The unstable image build is enabled. Checking latest version..."

  NEW_VERSION=$(versionCompare "${LATEST_UNSTABLE_VERSION}" "${LATEST_IMAGE_UNSTABLE_VERSION}")

  # Project Zomboid does not always have an open beta. When Build 42 became stable the
  # "unstable" beta was removed from Steam, but the news feed kept reporting a version for
  # it (the very same one as the stable build), so the script went on trying to build it
  # and SteamCMD answered "ERROR! Failed to set beta 'unstable'" every time. A beta is
  # only worth building while it is actually ahead of the stable build.
  UNSTABLE_AHEAD=$(versionCompare "${LATEST_UNSTABLE_VERSION}" "${LATEST_STABLE_VERSION}")

  if [ "${UNSTABLE_AHEAD}" != 1 ]; then
    echo -e "\n\nThe detected unstable version (${LATEST_UNSTABLE_VERSION}) is not ahead of the stable one (${LATEST_STABLE_VERSION}), so there is no open beta right now. Skipping the unstable image.\n\n"
    # Even with no beta open, retry a manager image whose base was published but whose
    # build or push failed in an earlier run.
    ensure_manager_image unstable latest-unstable-manager || exit 1
  elif [ "${FORCE_BUILD}" == "true" ] || [ "${UNSTABLE_OUTDATED}" == "true" ] || [ "${LATEST_IMAGE_UNSTABLE_VERSION}" == "" ] || [ "${NEW_VERSION}" == 1 ]; then
    if [ "${FORCE_BUILD}" == "true" ]; then
      echo -e "\n\nFORCE_BUILD is set, rebuilding the unstable image ($LATEST_UNSTABLE_VERSION) as a new revision...\n"
    elif [ "${UNSTABLE_OUTDATED}" == "true" ]; then
      echo -e "\n\nThe published unstable image is older than the last change to the Dockerfile or the scripts, rebuilding it ($LATEST_UNSTABLE_VERSION).\n"
    else
      echo -e "\n\nA new version of the unstable server was detected ($LATEST_UNSTABLE_VERSION). Creating the new image...\n"
    fi

    # An empty version would build the invalid tag "<image>:-unstable", but above all it
    # means the version detection failed and the script should stop instead of publishing
    # something wrong.
    if [ -z "${LATEST_UNSTABLE_VERSION}" ] || [ "${LATEST_UNSTABLE_VERSION}" == "0.0.0" ]; then
      echo -e "\n\n*** ERROR: no unstable version could be read from the Steam news feed, aborting ***\n\n"
      exit 1
    fi

    # Stop at the first failure instead of pushing tags that were never built.
    # Same as the stable image: an already published version is republished as the next
    # revision instead of overwriting the tag someone may have pinned.
    UNSTABLE_TAG=$(next_revision_tag "${LATEST_UNSTABLE_VERSION}" unstable)
    if [ "${UNSTABLE_TAG}" != "${LATEST_UNSTABLE_VERSION}-unstable" ]; then
      echo "Version ${LATEST_UNSTABLE_VERSION} is already published, publishing it as ${UNSTABLE_TAG} to leave the existing tag untouched"
    fi

    docker build --compress --no-cache --network=host --build-arg STEAMAPPBRANCH=pre-release -t ${DOCKER_IMAGE}:latest-unstable -t ${DOCKER_IMAGE}:${UNSTABLE_TAG} . || exit 1
    docker push ${DOCKER_IMAGE}:${UNSTABLE_TAG} || exit 1
    docker push ${DOCKER_IMAGE}:latest-unstable || exit 1
    # The manager image for this exact beta, e.g. 42.23.0-unstable-manager-v20261204.
    publish_manager_image "${UNSTABLE_TAG}" latest-unstable-manager || exit 1
  elif [ "${NEW_VERSION}" == 0 ]; then
    echo -e "\n\nThere is no new unstable version of the Zomboid server\n\n"
    # The base is up to date, but a manager image missing from an earlier failed run has
    # to be retried here, otherwise it would stay missing until the next server version.
    ensure_manager_image unstable latest-unstable-manager || exit 1
  elif [ "${NEW_VERSION}" == -1 ]; then
    echo -e "\n\nServer unstable version (${LATEST_UNSTABLE_VERSION}) is lower than latest docker version (${LATEST_IMAGE_UNSTABLE_VERSION})... Please, check this script because maybe is not working correctly\n\n"
  else
    echo -e "\n\nThere was an unknown error checking the unstable version.\n\n"
  fi
  echo "****************************************************************************"
  echo -e "\n\n"
fi

echo -e "\n\n****************************************************************************"
echo "Checking the latest stable version..."
NEW_VERSION=$(versionCompare "${LATEST_STABLE_VERSION}" "${LATEST_IMAGE_STABLE_VERSION}")

if [ "${FORCE_BUILD}" == "true" ] || [ "${STABLE_OUTDATED}" == "true" ] || [ "${LATEST_IMAGE_STABLE_VERSION}" == "" ] || [ "${NEW_VERSION}" == 1 ]; then
  if [ "${FORCE_BUILD}" == "true" ]; then
    echo -e "\n\nFORCE_BUILD is set, rebuilding the stable image ($LATEST_STABLE_VERSION) as a new revision...\n"
  elif [ "${STABLE_OUTDATED}" == "true" ]; then
    echo -e "\n\nThe published stable image is older than the last change to the Dockerfile or the scripts, rebuilding it ($LATEST_STABLE_VERSION).\n"
  else
    echo -e "\n\nA new version of the stable server was detected ($LATEST_STABLE_VERSION). Creating the new image...\n"
  fi

  # An empty version would build the invalid tag "<image>:-release", but above all it
  # means the version detection failed and the script should stop instead of publishing
  # something wrong.
  if [ -z "${LATEST_STABLE_VERSION}" ] || [ "${LATEST_STABLE_VERSION}" == "0.0.0" ]; then
    echo -e "\n\n*** ERROR: no stable version could be read from the Steam news feed, aborting ***\n\n"
    exit 1
  fi

  # Stop at the first failure. Only the exit status of the last push used to be reported,
  # so a failed build or a failed intermediate push was masked by the "latest" push that
  # followed it and the job still looked green.
  # Never overwrite a version tag that is already published: whoever pinned
  # 42.20.4-release has to keep getting the very same image. When the version is already
  # out and the image is built again (because the Dockerfile or the scripts changed), it
  # goes out as the next revision of that version instead, and the moving tags follow it.
  STABLE_TAG=$(next_revision_tag "${LATEST_STABLE_VERSION}" release)
  if [ "${STABLE_TAG}" != "${LATEST_STABLE_VERSION}-release" ]; then
    echo "Version ${LATEST_STABLE_VERSION} is already published, publishing it as ${STABLE_TAG} to leave the existing tag untouched"
  fi

  docker build --compress --no-cache --network=host -t ${DOCKER_IMAGE}:latest -t ${DOCKER_IMAGE}:latest-release -t ${DOCKER_IMAGE}:${STABLE_TAG} . || exit 1
  docker push ${DOCKER_IMAGE}:${STABLE_TAG} || exit 1
  docker push ${DOCKER_IMAGE}:latest-release || exit 1
  docker push ${DOCKER_IMAGE}:latest || exit 1
  # The manager image for this exact stable build, e.g. 42.22.2-release-manager-v20261204.
  publish_manager_image "${STABLE_TAG}" latest-release-manager latest-manager || exit 1
elif [ "${NEW_VERSION}" == 0 ]; then
  echo -e "\n\nThere is no new stable version of the Zomboid server\n\n"
  # The base is up to date, but a manager image missing from an earlier failed run has to
  # be retried here, otherwise it would stay missing until the next server version.
  ensure_manager_image release latest-release-manager latest-manager || exit 1
elif [ "${NEW_VERSION}" == -1 ]; then
  echo -e "\n\n*** ERROR: the detected stable version (${LATEST_STABLE_VERSION}) is older than the published image (${LATEST_IMAGE_STABLE_VERSION}) ***"
  echo -e "*** Versions do not move backwards, so the detection is reading the wrong thing. Fix it before trusting any tag this script writes. ***\n\n"
  exit 1
else
  echo -e "\n\n*** ERROR: the stable version check ended in a state this script does not handle (comparison returned '${NEW_VERSION}') ***\n\n"
  exit 1
fi
echo "****************************************************************************"
echo -e "\n\n"
