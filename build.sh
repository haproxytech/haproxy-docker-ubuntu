#!/bin/bash

DOCKER_TAG="haproxytech/haproxy-ubuntu"
HAPROXY_GITHUB_URL="https://github.com/haproxytech/haproxy-docker-ubuntu/blob/main"
# Every branch directory is built; STABLE_BRANCH names the one tagged as latest
HAPROXY_BRANCHES=$(printf '%s\n' [0-9]*/ | tr -d / | sort -V)
HAPROXY_CURRENT_BRANCH=$(cat STABLE_BRANCH 2>/dev/null)
HAPROXY_UPDATED=""
HAPROXY_FAILED=""
HAPROXY_PARTIAL=""
PUSH_FAILED=""
# Exit status of update.sh when only HAProxy could be updated
UPDATE_PARTIAL=100

# Arguments, in any order: "force" rebuilds branches without new releases,
# "test" builds and checks the images locally before committing
FORCE=""
TEST=""
for arg in "$@"; do
	case "$arg" in
	force) FORCE="yes" ;;
	test) TEST="yes" ;;
	*)
		echo "Unknown argument '$arg', expected force and/or test"
		exit 1
		;;
	esac
done

# A stray space or CR, or a branch without a directory, would match no
# branch here or in the image tagging workflow, and latest tags would
# silently stop moving
if ! [[ "$HAPROXY_CURRENT_BRANCH" =~ ^[0-9]+\.[0-9]+$ ]] || ! [ -f "$HAPROXY_CURRENT_BRANCH/Dockerfile" ]; then
	printf 'STABLE_BRANCH does not name a branch directory: %q\n' "$HAPROXY_CURRENT_BRANCH"
	exit 1
fi

# Branch directories get reset with git checkout below, which would silently
# discard local edits
if ! git diff --quiet HEAD --; then
	echo "Uncommitted changes in the working tree, refusing to run"
	exit 1
fi

GIT_BRANCH=$(git symbolic-ref --short HEAD) || exit 1

# update.sh fetches each GitHub release list once per run into this
# directory instead of once per branch, which keeps a run well within the
# API rate limit even without a GH_TOKEN
RELEASES_CACHE=$(mktemp -d) || exit 1
trap 'rm -rf "$RELEASES_CACHE"' EXIT
export RELEASES_CACHE

HAPROXY_SRC_URL="https://www.haproxy.org/download"
CURL=(curl -sfSL --retry 3 --retry-all-errors --connect-timeout 15 --max-time 60)

# Once the newest branch, the development one, has its first stable release
# on haproxy.org, make it the stable branch and add the next development
# branch as a copy of it: update.sh then pins the next branch's release and
# its src/devel/ download, and the branch loop commits and tags it. This runs
# before the loop so that every tag of this run already sees the new
# STABLE_BRANCH, and on every run, so that a next branch that haproxy.org does
# not list yet gets added later
promote_branch() {
	local devel releases latest index next
	devel=$(tail -1 <<<"$HAPROXY_BRANCHES")
	releases=$("${CURL[@]}" "$HAPROXY_SRC_URL/$devel/src/releases.json") || return 1
	latest=$(jq -r '.latest_release // empty' <<<"$releases") || return 1
	if ! [[ "$latest" =~ ^${devel//./\\.}\.[0-9]+$ ]]; then
		return 0
	fi

	if [ "$devel" != "$HAPROXY_CURRENT_BRANCH" ]; then
		echo "Promoting $devel to stable branch"
		echo "$devel" >STABLE_BRANCH
		# The usage examples follow the stable branch
		sed -i "s!:s6-${HAPROXY_CURRENT_BRANCH//./\\.}\b!:s6-$devel!g" README_short.md
		if ! git commit -m "Promote $devel to stable branch" -- STABLE_BRANCH README_short.md; then
			git checkout HEAD -- STABLE_BRANCH README_short.md
			return 1
		fi
		HAPROXY_CURRENT_BRANCH="$devel"
	fi

	# The lowest branch above devel in the download index, 3.6 as well as 4.0
	index=$("${CURL[@]}" "$HAPROXY_SRC_URL/") || return 1
	next=$(grep -oE '"[0-9]+\.[0-9]+/"' <<<"$index" | tr -d '"/' | { cat; echo "$devel"; } |
		sort -uV | awk -v d="$devel" 'f {print; exit} $0 == d {f=1}')
	if [ -z "$next" ]; then
		echo "No development branch after $devel on haproxy.org yet"
		return 0
	fi

	echo "Adding $next development branch"
	cp -a "$devel" "$next"
	sed -i "s!/${devel//./\\.}/!/$next/!g" "$next/haproxy.cfg"
	# Staged only, so that a failed update removes it again (reset_branch)
	git add -- "$next"
	HAPROXY_BRANCHES+=$'\n'"$next"
}

# Put branch directory $1 back as it is in HEAD; a branch directory that was
# never committed, added by promote_branch, is removed
reset_branch() {
	if git cat-file -e "HEAD:$1" 2>/dev/null; then
		git checkout HEAD -- "$1"
	else
		git rm -rqf -- "$1"
		rm -rf -- "$1"
	fi
}

test_image() {
	local dockerfile="$1" tag="$2" context="$3"

	docker build --pull -f "$dockerfile" -t "$tag" "$context" ||
		{
			echo "Failure building $tag"
			return 1
		}

	docker run --rm --entrypoint /usr/local/sbin/haproxy "$tag" -c -f /usr/local/etc/haproxy/haproxy.cfg ||
		{
			echo "Failure testing $tag"
			return 1
		}
}

# Build and check the plain image and, when there is one, the s6 image of
# branch $1 at release $2
test_branch() {
	local branch="$1" minor="$2"

	test_image "$branch/Dockerfile" "$DOCKER_TAG:$minor" "$branch" || return 1
	docker tag "$DOCKER_TAG:$minor" "$DOCKER_TAG:$branch"
	if [ "$branch" = "$HAPROXY_CURRENT_BRANCH" ]; then
		docker tag "$DOCKER_TAG:$minor" "$DOCKER_TAG:latest"
	fi

	if [ -f "$branch/Dockerfile.api" ]; then
		test_image "$branch/Dockerfile.api" "$DOCKER_TAG:s6-$minor" "$branch" || return 1
	fi
}

# Succeeds when version $2 is older than version $1
is_downgrade() {
	[ "$(printf '%s\n' "$1" "$2" | sort -V | tail -1)" != "$2" ]
}

push_release() {
	local tag="$1" remote_refs remote_head remote_tag

	# Read the refs on their own: in a pipeline a failed ls-remote would go
	# unnoticed and skip the checks
	remote_refs=$(git ls-remote origin "refs/heads/$GIT_BRANCH" "refs/tags/$tag") ||
		{
			echo "Cannot read origin/$GIT_BRANCH and tag $tag"
			return 1
		}
	remote_head=$(awk -v ref="refs/heads/$GIT_BRANCH" '$2 == ref {print $1}' <<<"$remote_refs")
	remote_tag=$(awk -v ref="refs/tags/$tag" '$2 == ref {print $1}' <<<"$remote_refs")
	if [ -n "$remote_head" ] && ! git merge-base --is-ancestor "$remote_head" HEAD 2>/dev/null; then
		echo "origin/$GIT_BRANCH has new commits, not pushing $tag"
		return 1
	fi

	git tag -f "$tag"

	# Pushing a tag to the commit it is already on changes nothing and
	# triggers no build, as for a forced rebuild without new commits: delete
	# and recreate it instead. It is put back if the push fails, so that the
	# release keeps its tag: image tagging relies on the tags to tell which
	# release of a branch is the newest
	if [ "$remote_tag" = "$(git rev-parse HEAD)" ]; then
		git push origin ":refs/tags/$tag" ||
			{
				echo "Failure deleting $tag to recreate it"
				return 1
			}
		if ! git push --atomic origin HEAD "refs/tags/$tag"; then
			echo "Failure pushing $tag"
			git push origin "refs/tags/$tag" ||
				echo "Tag $tag was deleted on origin and could not be restored"
			return 1
		fi
		return 0
	fi

	# Push the commit and the new or moved tag together, so that a failed push
	# changes neither, one tag per push: GitHub does not trigger workflows
	# when more than three tags are pushed at once. The lease rejects the push
	# when the tag changed on origin since it was read above
	git push --atomic --force-with-lease="refs/tags/$tag:$remote_tag" origin HEAD "refs/tags/$tag" ||
		{
			echo "Failure pushing $tag"
			return 1
		}
}

PROMOTE_FAILED=""
if ! promote_branch; then
	PROMOTE_FAILED="Failure promoting the development branch"
fi

for i in $HAPROXY_BRANCHES; do
	echo "Building HAProxy $i"

	DOCKERFILE="$i/Dockerfile"
	DOCKERFILE_API="$i/Dockerfile.api"
	HAPROXY_MINOR_OLD=$(awk -F= '/^ENV HAPROXY_MINOR=/ {print $2; exit}' "$DOCKERFILE")
	HAPROXY_SHA256_OLD=$(awk -F= '/^ENV HAPROXY_SHA256=/ {print $2; exit}' "$DOCKERFILE")
	DATAPLANE_MINOR_OLD=$(awk -F= '/^ENV DATAPLANE_MINOR=/ {print $2; exit}' "$DOCKERFILE")
	DATAPLANE_V2_MINOR_OLD=$(awk -F= '/^ENV DATAPLANE_V2_MINOR=/ {print $2; exit}' "$DOCKERFILE")
	GOPHERD_VERSION_OLD=""
	if [ -f "$DOCKERFILE_API" ]; then
		GOPHERD_VERSION_OLD=$(awk -F= '/^ARG GOPHERD_VERSION=/ {print $2; exit}' "$DOCKERFILE_API")
	fi

	# Status UPDATE_PARTIAL: HAProxy was updated but Dataplane API or gopherd
	# kept its pin. The HAProxy update still ships; the run fails at the end
	./update.sh "$i"
	UPDATE_STATUS=$?
	if [ "$UPDATE_STATUS" -eq "$UPDATE_PARTIAL" ]; then
		HAPROXY_PARTIAL="$HAPROXY_PARTIAL $i"
	elif [ "$UPDATE_STATUS" -ne 0 ]; then
		echo "Failure updating $i branch"
		HAPROXY_FAILED="$HAPROXY_FAILED $i"
		reset_branch "$i"
		continue
	fi

	HAPROXY_MINOR=$(awk -F= '/^ENV HAPROXY_MINOR=/ {print $2; exit}' "$DOCKERFILE")
	HAPROXY_SHA256=$(awk -F= '/^ENV HAPROXY_SHA256=/ {print $2; exit}' "$DOCKERFILE")
	DATAPLANE_MINOR=$(awk -F= '/^ENV DATAPLANE_MINOR=/ {print $2; exit}' "$DOCKERFILE")
	DATAPLANE_V2_MINOR=$(awk -F= '/^ENV DATAPLANE_V2_MINOR=/ {print $2; exit}' "$DOCKERFILE")
	GOPHERD_VERSION=""
	if [ -f "$DOCKERFILE_API" ]; then
		GOPHERD_VERSION=$(awk -F= '/^ARG GOPHERD_VERSION=/ {print $2; exit}' "$DOCKERFILE_API")
	fi

	# Never go backwards, e.g. to a stale devel release after a failed lookup
	DOWNGRADE=""
	is_downgrade "$HAPROXY_MINOR_OLD" "$HAPROXY_MINOR" &&
		DOWNGRADE="HAProxy from $HAPROXY_MINOR_OLD to $HAPROXY_MINOR"
	is_downgrade "$DATAPLANE_MINOR_OLD" "$DATAPLANE_MINOR" &&
		DOWNGRADE="Dataplane API from $DATAPLANE_MINOR_OLD to $DATAPLANE_MINOR"
	is_downgrade "$DATAPLANE_V2_MINOR_OLD" "$DATAPLANE_V2_MINOR" &&
		DOWNGRADE="Dataplane API v2 from $DATAPLANE_V2_MINOR_OLD to $DATAPLANE_V2_MINOR"
	is_downgrade "$GOPHERD_VERSION_OLD" "$GOPHERD_VERSION" &&
		DOWNGRADE="gopherd from $GOPHERD_VERSION_OLD to $GOPHERD_VERSION"
	if [ -n "$DOWNGRADE" ]; then
		echo "Refusing to downgrade $DOWNGRADE in $i branch"
		HAPROXY_FAILED="$HAPROXY_FAILED $i"
		reset_branch "$i"
		continue
	fi

	if [ -z "$FORCE" ]; then
		if [ "$HAPROXY_MINOR_OLD" = "$HAPROXY_MINOR" ] &&
			[ "$HAPROXY_SHA256_OLD" = "$HAPROXY_SHA256" ] &&
			[ "$DATAPLANE_MINOR_OLD" = "$DATAPLANE_MINOR" ] &&
			[ "$DATAPLANE_V2_MINOR_OLD" = "$DATAPLANE_V2_MINOR" ] &&
			[ "$GOPHERD_VERSION_OLD" = "$GOPHERD_VERSION" ]; then
			echo "No new releases, not building $i branch"
			reset_branch "$i"
			continue
		fi
	fi

	# A branch whose images do not build is skipped like a failed update, so
	# the remaining branches still get their releases
	if [ -n "$TEST" ] && ! test_branch "$i" "$HAPROXY_MINOR"; then
		HAPROXY_FAILED="$HAPROXY_FAILED $i"
		reset_branch "$i"
		continue
	fi

	# Name what changed in the commit message; only HAProxy releases are
	# listed in the README commit message
	if ! git cat-file -e "HEAD:$i" 2>/dev/null; then
		COMMIT_MSG="Add $i branch, triggered by $HAPROXY_MINOR release"
	elif [ "$HAPROXY_MINOR_OLD" != "$HAPROXY_MINOR" ]; then
		COMMIT_MSG="Automated commit triggered by $HAPROXY_MINOR release(s)"
	elif [ "$HAPROXY_SHA256_OLD" != "$HAPROXY_SHA256" ]; then
		COMMIT_MSG="Automated commit triggered by a replaced HAProxy $HAPROXY_MINOR tarball"
	elif [ "$DATAPLANE_MINOR_OLD" != "$DATAPLANE_MINOR" ]; then
		COMMIT_MSG="Automated commit triggered by Dataplane API $DATAPLANE_MINOR release for $HAPROXY_MINOR"
	elif [ "$DATAPLANE_V2_MINOR_OLD" != "$DATAPLANE_V2_MINOR" ]; then
		COMMIT_MSG="Automated commit triggered by Dataplane API $DATAPLANE_V2_MINOR release for $HAPROXY_MINOR"
	elif [ "$GOPHERD_VERSION_OLD" != "$GOPHERD_VERSION" ]; then
		COMMIT_MSG="Automated commit triggered by gopherd $GOPHERD_VERSION release for $HAPROXY_MINOR"
	else
		COMMIT_MSG="Automated rebuild of $HAPROXY_MINOR"
	fi

	# Only commit when something changed (force rebuilds have nothing to
	# commit), and never tag after a failed commit: the tag would point at
	# the previous release's files under the new version
	if ! git diff --quiet HEAD -- "$i"; then
		if ! git commit -m "$COMMIT_MSG" -- "$i"; then
			echo "Failure committing $i branch"
			HAPROXY_FAILED="$HAPROXY_FAILED $i"
			reset_branch "$i"
			continue
		fi
	fi
	if [ "$HAPROXY_MINOR_OLD" != "$HAPROXY_MINOR" ]; then
		HAPROXY_UPDATED="$HAPROXY_UPDATED $HAPROXY_MINOR"
	fi
	# The remaining branches and the README would fail to push the same way:
	# stop there, but still report everything below
	if ! push_release "$HAPROXY_MINOR"; then
		HAPROXY_FAILED="$HAPROXY_FAILED $i"
		PUSH_FAILED="$i"
		break
	fi
done

HAPROXY_NOT_PROCESSED=""
if [ -n "$PUSH_FAILED" ]; then
	after=""
	for j in $HAPROXY_BRANCHES; do
		if [ -n "$after" ]; then
			HAPROXY_NOT_PROCESSED="$HAPROXY_NOT_PROCESSED $j"
		fi
		if [ "$j" = "$PUSH_FAILED" ]; then
			after="yes"
		fi
	done
fi

# Regenerate on every run, so STABLE_BRANCH or branch directory changes show
# up without waiting for a release; it is only committed when it changed.
# Not after a failed push: pushing the README would fail the same way
README_FAILED=""
if [ -n "$PUSH_FAILED" ]; then
	README_FAILED="README.md not regenerated after the failed push"
else
	echo -e "# Supported tags and respective \`Dockerfile\` links\n" >README.md
	while read -r i; do
		short=$(echo "$i" | cut -d. -f1-2 | cut -d- -f1)
		# s6 images are only built for branches with a Dockerfile.api
		s6=""
		if [ -f "$short/Dockerfile.api" ]; then
			s6="yes"
		fi
		tags="\`$i\`"
		[ -n "$s6" ] && tags="$tags, \`s6-$i\`"
		if [ "$short" != "$i" ]; then
			tags="$tags, \`$short\`"
			[ -n "$s6" ] && tags="$tags, \`s6-$short\`"
		fi
		if [ "$short" = "$HAPROXY_CURRENT_BRANCH" ]; then
			tags="$tags, \`latest\`"
			[ -n "$s6" ] && tags="$tags, \`s6-latest\`"
		fi
		echo -e "-\t[$tags]($HAPROXY_GITHUB_URL/$short/Dockerfile)" >>README.md
	done < <(awk -F= '/^ENV HAPROXY_MINOR=/ {print $2}' ./*/Dockerfile | sort -u -r -V)
	echo >>README.md
	cat README_short.md >>README.md

	if ! git diff --quiet -- README.md; then
		README_MSG="README regen"
		if [ -n "$HAPROXY_UPDATED" ]; then
			README_MSG="README regen triggered by${HAPROXY_UPDATED} release(s)"
		fi
		if ! git commit -m "$README_MSG" -- README.md; then
			README_FAILED="Failure committing README.md"
		elif ! git push origin HEAD; then
			README_FAILED="Failure pushing README.md"
		fi
	fi
fi

# Fail the run so that skipped branches and held back Dataplane API or
# gopherd updates do not go unnoticed
if [ -n "$HAPROXY_PARTIAL" ]; then
	echo "Branches that kept their Dataplane API or gopherd pin:$HAPROXY_PARTIAL"
fi
if [ -n "$HAPROXY_FAILED" ]; then
	echo "Failed branches:$HAPROXY_FAILED"
fi
if [ -n "$HAPROXY_NOT_PROCESSED" ]; then
	echo "Branches not processed after the failed push:$HAPROXY_NOT_PROCESSED"
fi
if [ -n "$README_FAILED" ]; then
	echo "$README_FAILED"
fi
if [ -n "$PROMOTE_FAILED" ]; then
	echo "$PROMOTE_FAILED"
fi
if [ -n "$HAPROXY_PARTIAL" ] || [ -n "$HAPROXY_FAILED" ] || [ -n "$README_FAILED" ] || [ -n "$PROMOTE_FAILED" ]; then
	exit 1
fi
