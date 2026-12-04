set dotenv-filename := "image-template.env"
set dotenv-load := true

export image_name := env_var("IMAGE_NAME")
export default_tag := env_var("DEFAULT_TAG")
export bib_image := env_var("BIB_IMAGE")
export source_repository := env("SOURCE_REPOSITORY", env_var("REPO_ORGANIZATION") + "/bluebonnet")
export image_desc := env_var("IMAGE_DESC")
export image_keywords := env_var("IMAGE_KEYWORDS")
export image_logo_url := env_var("IMAGE_LOGO_URL")

alias build-vm := build-qcow2
alias rebuild-vm := rebuild-qcow2
alias run-vm := run-vm-qcow2

[private]
default:
    @just --list

# Check Just Syntax
[group('Just')]
check:
    #!/usr/bin/env bash
    find . -type f -name "*.just" | while read -r file; do
    	echo "Checking syntax: $file"
    	just --unstable --fmt --check -f $file
    done
    echo "Checking syntax: Justfile"
    just --unstable --fmt --check -f Justfile

# Fix Just Syntax
[group('Just')]
fix:
    #!/usr/bin/env bash
    find . -type f -name "*.just" | while read -r file; do
    	echo "Checking syntax: $file"
    	just --unstable --fmt -f $file
    done
    echo "Checking syntax: Justfile"
    just --unstable --fmt -f Justfile || { exit 1; }

# Clean Repo
[group('Utility')]
clean:
    #!/usr/bin/env bash
    set -eoux pipefail
    touch _build
    find *_build* -exec rm -rf {} \;
    rm -f previous.manifest.json
    rm -f changelog.md
    rm -f output.env
    rm -rf output/

# Sudo Clean Repo
[group('Utility')]
[private]
sudo-clean:
    just sudoif just clean

# sudoif bash function
[group('Utility')]
[private]
sudoif command *args:
    #!/usr/bin/env bash
    function sudoif(){
        if [[ "${UID}" -eq 0 ]]; then
            "$@"
        elif [[ "$(command -v sudo)" && -n "${SSH_ASKPASS:-}" ]] && [[ -n "${DISPLAY:-}" || -n "${WAYLAND_DISPLAY:-}" ]]; then
            sudo --askpass "$@" || exit 1
        elif [[ "$(command -v sudo)" ]]; then
            sudo "$@" || exit 1
        else
            exit 1
        fi
    }
    sudoif {{ command }} {{ args }}

# Build the image using the specified parameters
build $target_image=image_name $tag=default_tag:
    #!/usr/bin/env bash
    set -euo pipefail

    variant=${target_image##*/}
    base_image=${BASE_IMAGE:-ghcr.io/ublue-os/${variant/#bluebonnet/bluefin}:${tag}}
    labels=(
        --label "containers.bootc=1"
        --label "io.artifacthub.package.deprecated=false"
        --label "io.artifacthub.package.keywords=${image_keywords}"
        --label "io.artifacthub.package.license=Apache-2.0"
        --label "io.artifacthub.package.logo-url=${image_logo_url}"
        --label "io.artifacthub.package.prerelease=false"
        --label "org.opencontainers.image.created=$(date -u +%FT%TZ)"
        --label "org.opencontainers.image.description=${image_desc}"
        --label "org.opencontainers.image.title=${variant}"
        --label "org.opencontainers.image.vendor=${source_repository%%/*}"
    )
    if [[ -z "$(git status --porcelain)" ]]; then
        revision=$(git rev-parse HEAD)
        readme_url="https://raw.githubusercontent.com/${source_repository}/${revision}/README.md"
        labels+=(
            --label "io.artifacthub.package.readme-url=${readme_url}"
            --label "org.opencontainers.image.documentation=${readme_url}"
            --label "org.opencontainers.image.revision=${revision}"
            --label "org.opencontainers.image.source=https://github.com/${source_repository}/blob/${revision}/Containerfile"
            --label "org.opencontainers.image.url=https://github.com/${source_repository}/tree/${revision}"
            --label "org.opencontainers.image.version=${tag}.$(date -u +%Y%m%d)-${revision:0:7}"
        )
    fi

    podman build \
        --build-arg "BASE_IMAGE=${base_image}" \
        "${labels[@]}" \
        --pull=newer \
        --tag "${target_image}:${tag}" \
        .

# Split the image for smaller updates using Chunkah
rechunk $target_image=image_name $tag=default_tag:
    #!/usr/bin/env bash
    set -euo pipefail

    workdir=$(mktemp -d ./_build_chunkah.XXXXXX)
    trap 'rm -rf -- "$workdir"' EXIT
    image="${target_image}:${tag}"
    podman image inspect "$image" > "$workdir/config.json"
    mkdir "$workdir/output"

    podman run --rm --network=none \
        --mount "type=image,src=${image},target=/chunkah" \
        --volume "${PWD}/${workdir}/config.json:/chunkah-config.json:ro,Z" \
        --volume "${PWD}/${workdir}/output:/run/out:Z" \
        quay.io/coreos/chunkah:latest \
        build --verbose --compressed --max-layers 128 --prune /sysroot/ \
        --label ostree.commit- --label ostree.final-diffid- \
        --config /chunkah-config.json --output oci:/run/out/chunked

    chunked_image=$(podman pull "oci:${workdir}/output/chunked")
    podman tag "$chunked_image" "$image"

# Split the image for smaller updates using rpm-ostree
ostree-rechunk $target_image=image_name $tag=default_tag:
    #!/usr/bin/env bash
    set -euo pipefail

    image="${target_image}:${tag}"
    repository=$(podman image inspect --format '{{ '{{.RepoTags}}' }}' "$image")
    read -r -a references <<< "${repository:1:-1}"
    # Podman uses the localhost prefix for local names without a registry.
    for reference in "${references[@]}"; do
        if [[ "$reference" == "$image" || "$reference" == "localhost/${image}" ]]; then
            image=$reference
            break
        fi
    done
    graphroot=$(podman info --format '{{ '{{.Store.GraphRoot}}' }}')

    podman run --rm --pull=never --network=none --privileged \
        --mount "type=image,src=${image},target=/rpm-ostree" \
        --mount "type=bind,src=${graphroot},target=/run/host-container-storage,rw" \
        --mount type=tmpfs,target=/run/rpm-ostree-storage \
        --entrypoint /usr/bin/rpm-ostree "$image" \
        compose build-chunked-oci --max-layers 127 --format-version=2 --bootc \
        --rootfs /rpm-ostree \
        --output "containers-storage:[overlay@/run/host-container-storage+/run/rpm-ostree-storage]${image}"

# Generate published tags for a local build
[group('Utility')]
generate-build-tags $tag=default_tag:
    #!/usr/bin/env bash
    set -euo pipefail

    build_date=$(date -u +%Y%m%d)
    tags=("$tag" "${tag}.${build_date}" "$build_date" "${tag}-${build_date}")
    if [[ -z "$(git status --porcelain)" ]]; then
        revision=$(git rev-parse --short=7 HEAD)
        tags+=("${tag}-${revision}" "${tag}-${build_date}-${revision}" "${build_date}-${revision}")
    fi
    printf '%s\n' "${tags[*]}"

# Apply aliases to the locally built image
[group('Utility')]
tag-images $target_image $tag $aliases:
    #!/usr/bin/env bash
    set -euo pipefail

    read -r -a tags <<< "$aliases"
    refs=()
    for alias_tag in "${tags[@]}"; do
        refs+=("${target_image}:${alias_tag}")
    done
    podman tag "${target_image}:${tag}" "${refs[@]}"

# Command: _rootful_load_image
# Description: This script checks if the current user is root or running under sudo. If not, it attempts to resolve the image tag using podman inspect.
#              If the image is found, it loads it into rootful podman. If the image is not found, it pulls it from the repository.
#
# Parameters:
#   $target_image - The name of the target image to be loaded or pulled.
#   $tag - The tag of the target image to be loaded or pulled. Default is 'default_tag'.
#
# Example usage:
#   _rootful_load_image my_image latest
#
# Steps:
# 1. Check if the script is already running as root or under sudo.
# 2. Check if target image is in the non-root podman container storage)
# 3. If the image is found, load it into rootful podman using podman scp.
# 4. If the image is not found, pull it from the remote repository into reootful podman.

_rootful_load_image $target_image=image_name $tag=default_tag:
    #!/usr/bin/env bash
    set -eoux pipefail

    # Check if already running as root or under sudo
    if [[ -n "${SUDO_USER:-}" || "${UID}" -eq "0" ]]; then
        echo "Already root or running under sudo, no need to load image from user podman."
        exit 0
    fi

    # Try to resolve the image tag using podman inspect
    set +e
    resolved_tag=$(podman inspect -t image "${target_image}:${tag}" | jq -r '.[].RepoTags.[0]')
    return_code=$?
    set -e

    USER_IMG_ID=$(podman images --filter reference="${target_image}:${tag}" --format "'{{ '{{.ID}}' }}'")

    if [[ $return_code -eq 0 ]]; then
        # If the image is found, load it into rootful podman
        ID=$(just sudoif podman images --filter reference="${target_image}:${tag}" --format "'{{ '{{.ID}}' }}'")
        if [[ "$ID" != "$USER_IMG_ID" ]]; then
            # If the image ID is not found or different from user, copy the image from user podman to root podman
            COPYTMP=$(mktemp -p "${PWD}" -d -t _build_podman_scp.XXXXXXXXXX)
            just sudoif TMPDIR=${COPYTMP} podman image scp ${UID}@localhost::"${target_image}:${tag}" root@localhost::"${target_image}:${tag}"
            rm -rf "${COPYTMP}"
        fi
    else
        # If the image is not found, pull it from the repository
        just sudoif podman pull "${target_image}:${tag}"
    fi

# Build a bootc bootable image using Bootc Image Builder (BIB)
# Converts a container image to a bootable image
# Parameters:
#   target_image: The name of the image to build (ex. localhost/fedora)
#   tag: The tag of the image to build (ex. latest)
#   type: The type of image to build (ex. qcow2, raw, iso)
#   config: The configuration file to use for the build (default: disk_config/disk.toml)

# Example: just _rebuild-bib localhost/fedora latest qcow2 disk_config/disk.toml
_build-bib $target_image $tag $type $config: (_rootful_load_image target_image tag)
    #!/usr/bin/env bash
    set -euo pipefail

    args="--type ${type} "
    args+="--use-librepo=True "
    args+="--rootfs=btrfs"

    BUILDTMP=$(mktemp -p "${PWD}" -d -t _build-bib.XXXXXXXXXX)

    sudo podman run \
      --rm \
      -it \
      --privileged \
      --pull=newer \
      --net=host \
      --security-opt label=type:unconfined_t \
      -v $(pwd)/${config}:/config.toml:ro \
      -v $BUILDTMP:/output \
      -v /var/lib/containers/storage:/var/lib/containers/storage \
      "${bib_image}" \
      ${args} \
      "${target_image}:${tag}"

    mkdir -p output
    sudo mv -f $BUILDTMP/* output/
    sudo rmdir $BUILDTMP
    sudo chown -R $USER:$USER output/

# Podman builds the image from the Containerfile and creates a bootable image
# Parameters:
#   target_image: The name of the image to build (ex. localhost/fedora)
#   tag: The tag of the image to build (ex. latest)
#   type: The type of image to build (ex. qcow2, raw, iso)
#   config: The configuration file to use for the build (deafult: disk_config/disk.toml)

# Example: just _rebuild-bib localhost/fedora latest qcow2 disk_config/disk.toml
_rebuild-bib $target_image $tag $type $config: (build target_image tag) && (_build-bib target_image tag type config)

# Build a QCOW2 virtual machine image
[group('Build Virtal Machine Image')]
build-qcow2 $target_image=("localhost/" + image_name) $tag=default_tag: && (_build-bib target_image tag "qcow2" "disk_config/disk.toml")

# Build a RAW virtual machine image
[group('Build Virtal Machine Image')]
build-raw $target_image=("localhost/" + image_name) $tag=default_tag: && (_build-bib target_image tag "raw" "disk_config/disk.toml")

# Build an ISO virtual machine image
[group('Build Virtal Machine Image')]
build-iso $target_image=("localhost/" + image_name) $tag=default_tag: && (_build-bib target_image tag "iso" "disk_config/iso.toml")

# Rebuild a QCOW2 virtual machine image
[group('Build Virtal Machine Image')]
rebuild-qcow2 $target_image=("localhost/" + image_name) $tag=default_tag: && (_rebuild-bib target_image tag "qcow2" "disk_config/disk.toml")

# Rebuild a RAW virtual machine image
[group('Build Virtal Machine Image')]
rebuild-raw $target_image=("localhost/" + image_name) $tag=default_tag: && (_rebuild-bib target_image tag "raw" "disk_config/disk.toml")

# Rebuild an ISO virtual machine image
[group('Build Virtal Machine Image')]
rebuild-iso $target_image=("localhost/" + image_name) $tag=default_tag: && (_rebuild-bib target_image tag "iso" "disk_config/iso.toml")

# Run a virtual machine with the specified image type and configuration
_run-vm $target_image $tag $type $config:
    #!/usr/bin/env bash
    set -eoux pipefail

    # Determine the image file based on the type
    image_file="output/${type}/disk.${type}"
    if [[ $type == iso ]]; then
        image_file="output/bootiso/install.iso"
    fi

    # Build the image if it does not exist
    if [[ ! -f "${image_file}" ]]; then
        just "build-${type}" "$target_image" "$tag"
    fi

    # Determine an available port to use
    port=8006
    while grep -q :${port} <<< $(ss -tunalp); do
        port=$(( port + 1 ))
    done
    echo "Using Port: ${port}"
    echo "Connect to http://localhost:${port}"

    # Set up the arguments for running the VM
    run_args=()
    run_args+=(--rm --privileged)
    run_args+=(--pull=newer)
    run_args+=(--publish "127.0.0.1:${port}:8006")
    run_args+=(--env "CPU_CORES=4")
    run_args+=(--env "RAM_SIZE=8G")
    run_args+=(--env "DISK_SIZE=64G")
    run_args+=(--env "TPM=Y")
    run_args+=(--env "GPU=Y")
    run_args+=(--device=/dev/kvm)
    run_args+=(--volume "${PWD}/${image_file}":"/boot.${type}")
    run_args+=(docker.io/qemux/qemu)

    # Run the VM and open the browser to connect
    (sleep 30 && xdg-open http://localhost:"$port") &
    podman run "${run_args[@]}"

# Run a virtual machine from a QCOW2 image
[group('Run Virtal Machine')]
run-vm-qcow2 $target_image=("localhost/" + image_name) $tag=default_tag: && (_run-vm target_image tag "qcow2" "disk_config/disk.toml")

# Run a virtual machine from a RAW image
[group('Run Virtal Machine')]
run-vm-raw $target_image=("localhost/" + image_name) $tag=default_tag: && (_run-vm target_image tag "raw" "disk_config/disk.toml")

# Run a virtual machine from an ISO
[group('Run Virtal Machine')]
run-vm-iso $target_image=("localhost/" + image_name) $tag=default_tag: && (_run-vm target_image tag "iso" "disk_config/iso.toml")

# Run a virtual machine using systemd-vmspawn
[group('Run Virtal Machine')]
spawn-vm rebuild="0" type="qcow2" ram="6G":
    #!/usr/bin/env bash

    set -euo pipefail

    [ "{{ rebuild }}" -eq 1 ] && echo "Rebuilding the ISO" && just build-vm {{ rebuild }} {{ type }}

    systemd-vmspawn \
      -M "bootc-image" \
      --console=gui \
      --cpus=2 \
      --ram=$(echo {{ ram }}| numfmt --from=iec) \
      --network-user-mode \
      --vsock=false --pass-ssh-key=false \
      -i ./output/**/*.{{ type }}

# Runs shell check on all Bash scripts
lint:
    #!/usr/bin/env bash
    set -eoux pipefail
    # Check if shellcheck is installed
    if ! command -v shellcheck &> /dev/null; then
        echo "shellcheck could not be found. Please install it."
        exit 1
    fi
    # Run shellcheck on all Bash scripts
    find . -iname "*.sh" -type f -exec shellcheck "{}" +

# Runs shfmt on all Bash scripts
format:
    #!/usr/bin/env bash
    set -eoux pipefail
    # Check if shfmt is installed
    if ! command -v shfmt &> /dev/null; then
        echo "shfmt could not be found. Please install it."
        exit 1
    fi
    # Run shfmt on all Bash scripts
    find . -iname "*.sh" -type f -exec shfmt --write "{}" +
