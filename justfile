set shell := ["bash", "-euo", "pipefail", "-c"]

base := env("BASE", "ghcr.io/defrostediceman/fedora-bootc:45")
# a loop mount needs root
sudo := if `id -u` == "0" { "" } else { "sudo" }
shellcheck := "docker.io/koalaman/shellcheck:v0.11.0@sha256:61862eba1fcf09a484ebcc6feea46f1782532571a34ed51fedf90dd25f925a8d"

[private]
default:
    @just --list --unsorted

# The nvidia sysext's version: the base's kernel, then a hash of everything in nvidia/
nvidia-version:
    #!/usr/bin/env bash
    set -euo pipefail
    kver=$(podman run --rm --pull=newer {{ base }} ls /usr/lib/modules)
    [[ $kver != *$'\n'* ]] || { echo "the base holds more than one kernel" >&2; exit 1; }
    hash=$(cd nvidia && find . \( -type f -o -type l \) | LC_ALL=C sort | while read -r f; do
        stat -c '%n %a' "$f"
        if [[ -L $f ]]; then readlink "$f"; else cat "$f"; fi
    done | sha256sum | cut -c1-12)
    echo "$kver-$hash"

# Build the nvidia sysext's tree into OUT/tree, its modules signed with the module signing key
nvidia-tree out:
    #!/usr/bin/env bash
    set -euo pipefail
    version=$({{ just_executable() }} --justfile {{ justfile() }} nvidia-version)
    keys=$(mktemp -d)
    trap 'rm -rf -- "$keys"' EXIT
    if [[ -n ${MOK_PRIVATE_KEY:-} && -n ${MOK_CERT_DER:-} ]]; then
        base64 -d <<< "$MOK_PRIVATE_KEY" > "$keys/key"
        base64 -d <<< "$MOK_CERT_DER" > "$keys/cert"
    elif [[ ${GITHUB_REF_TYPE:-} == tag ]]; then
        echo "a release needs MOK_PRIVATE_KEY & MOK_CERT_DER: its modules would not load with Secure Boot" >&2
        exit 1
    else
        echo "signing with a test key made for this build"
        (umask 077; openssl req -new -x509 -newkey rsa:2048 -nodes -days 2 -subj "/CN=test module signing" \
            -addext extendedKeyUsage=codeSigning -keyout "$keys/key" -outform DER -out "$keys/cert" 2> /dev/null)
    fi
    rm -rf -- "{{ out }}/tree"
    mkdir -p "{{ out }}"
    podman build --pull=newer --build-arg BASE={{ base }} --build-arg KVER="${version%-*}" \
        --secret id=MOK_PRIVATE_KEY,src="$keys/key" --secret id=MOK_CERT_DER,src="$keys/cert" \
        --output type=local,dest="{{ out }}/tree" -f nvidia/Containerfile .
    echo "$version" > "{{ out }}/version"

# Pack OUT/tree as OUT/nvidia-<version>-x86-64.raw, as the sysext action does
nvidia-pack out:
    #!/usr/bin/env bash
    set -euo pipefail
    d=$({{ just_executable() }} --justfile {{ justfile() }} _actions)
    SYSEXT_NAME=nvidia SYSEXT_VERSION=$(< "{{ out }}/version") SYSEXT_TREE="{{ out }}/tree" SYSEXT_ARCH=x86-64 \
        SYSEXT_ID=fedora SYSEXT_VERSION_ID=45 SYSEXT_RELOAD_MANAGER=1 \
        {{ just_executable() }} --justfile "$d/just/shared.just" --working-directory . sysext "{{ out }}"

# Check RAW on the base: it validates, is labelled & each driver choice resolves to its own modules
nvidia-test raw:
    #!/usr/bin/env bash
    set -euo pipefail
    raw=$(realpath -e -- "{{ raw }}")
    {{ sudo }} podman run --rm --pull=newer --privileged --security-opt label=disable -v /dev:/dev -v "$raw:/nvidia.raw:ro" {{ base }} bash -euo pipefail -c '
        fail() { echo "FAIL $*" >&2; exit 1; }
        kver=$(ls /usr/lib/modules)
        systemd-dissect --validate /nvidia.raw > /dev/null || fail "systemd-dissect rejects it"
        mnt=$(mktemp -d)
        systemd-dissect --mount --read-only /nvidia.raw "$mnt"
        trap "systemd-dissect --umount $mnt" EXIT
        bad=$(find "$mnt" -printf "%Z %P\n" | grep -m1 -E "^\?|:unlabeled_t:" || true)
        [[ -z $bad ]] || fail "unlabelled: $bad"
        [[ $(stat -c %C "$mnt/usr/lib/modules/$kver/extra/nvdriver/nvidia_rs.ko") == *:modules_object_t:* ]] || fail "modules are not modules_object_t"
        [[ $(stat -L -c %C "$mnt/usr/lib64/libcuda.so.1") =~ :(lib_t|textrel_shlib_t): ]] || fail "libcuda is not labelled as a library"
        for ko in "$mnt"/usr/lib/modules/"$kver"/extra/*/*.ko; do [[ -n $(modinfo -F signer "$ko") ]] || fail "$ko is unsigned"; done
        root=$(mktemp -d)
        mkdir "$root/lib"
        cp -a /usr/lib/modules "$root/lib/"
        cp -a "$mnt/usr/lib/modules/." "$root/lib/modules/"
        conf=$(mktemp -d)
        cp -a "$mnt/usr/share/nvidia-sysext/." "$conf/"
        ln -s nvdriver.conf "$conf/nvidia-driver.conf"
        modprobe -C "$conf/nvidia-driver.conf" -d "$root" -S "$kver" -n -v nvidia-gpu > /tmp/chain
        grep -q "extra/nvdriver/nvidia_rs_drm.ko modeset=1" /tmp/chain || fail "nvdriver is not the default"
        ! grep -q "extra/nvidia/" /tmp/chain || fail "the default loads NVIDIA modules too"
        [[ $(readlink "$mnt/usr/lib/modprobe.d/nvidia-driver.conf") == ../../share/nvidia-sysext/nvdriver.conf ]] || fail "nvdriver is not the default"
        modprobe -C "$conf/nvidia-open.conf" -d "$root" -S "$kver" -n -v nvidia-gpu > /tmp/chain
        grep -q "extra/nvidia/nvidia-drm.ko modeset=1 fbdev=1" /tmp/chain || fail "nvidia-open.conf does not choose the open modules"
        ! grep -q "extra/nvdriver/" /tmp/chain || fail "nvidia-open.conf loads nvdriver too"
        echo "ok   $(basename {{ raw }}): validates, labelled, signed & both driver choices resolve"
    '

# Build, pack & check the nvidia sysext into OUT
nvidia out="dist":
    {{ just_executable() }} --justfile {{ justfile() }} nvidia-tree "{{ out }}"
    {{ just_executable() }} --justfile {{ justfile() }} nvidia-pack "{{ out }}"
    {{ just_executable() }} --justfile {{ justfile() }} nvidia-test "{{ out }}/nvidia-$(< "{{ out }}/version")-x86-64.raw"

# The release's files for TAG, written to the empty directory OUT
assets tag out:
    #!/usr/bin/env bash
    set -euo pipefail
    [[ -z $(ls -A "{{ out }}" 2>/dev/null) ]] || { echo "{{ out }} is not empty" >&2; exit 1; }
    work=$(mktemp -d)
    trap 'rm -rf -- "$work"' EXIT
    {{ just_executable() }} --justfile {{ justfile() }} nvidia "$work"
    mkdir -p "{{ out }}"
    cp -- "$work"/nvidia-*.raw "{{ out }}/"
    ls -l "{{ out }}"

# Lint the scripts the sysexts ship
check:
    podman run --rm --security-opt label=disable -v "$PWD:/src:ro" -w /src {{ shellcheck }} nvidia/usr/libexec/nvidia-cdi-generate
    {{ just_executable() }} --justfile {{ justfile() }} --fmt --check --unstable

# The shared actions: the copy ACTIONS names, as under act, or main, cached
_actions:
    #!/usr/bin/env bash
    set -euo pipefail
    if [[ -n ${ACTIONS:-} ]]; then realpath -e -- "$ACTIONS"; exit 0; fi
    d=${XDG_CACHE_HOME:-$HOME/.cache}/defrostediceman-actions/repo
    if [[ ! -d "$d/.git" ]]; then
        rm -rf "$d.new"
        git clone -q https://github.com/defrostediceman/actions "$d.new"
        rm -rf "$d" && mv "$d.new" "$d"
    elif git -C "$d" fetch -q origin main; then
        git -C "$d" checkout -q --force --detach FETCH_HEAD && git -C "$d" clean -qfdx
    else
        echo "offline: using the cached actions at $(git -C "$d" rev-parse --short HEAD)" >&2
    fi
    echo "$d"

# CI under act, with the shared actions: just act [JOB] [WORKFLOW] [EVENT]
[positional-arguments]
act *args:
    #!/usr/bin/env bash
    set -euo pipefail
    d=$({{ just_executable() }} --justfile {{ justfile() }} _actions)
    ACTIONS=${ACTIONS:-$d} exec {{ just_executable() }} --justfile "$d/just/shared.just" --working-directory . act "$@"

# Lints the commits after FROM up to TO, or TITLE, as CI does
[positional-arguments]
commitlint from="origin/main" to="HEAD":
    #!/usr/bin/env bash
    set -euo pipefail
    d=$({{ just_executable() }} --justfile {{ justfile() }} _actions)
    FROM=$1 TO=$2 exec {{ just_executable() }} --justfile "$d/just/shared.just" --working-directory . lint
