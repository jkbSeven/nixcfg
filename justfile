host := `hostname`
default_switch_config := if host == "nixos-pc" { 
    "pc" 
} else if host == "nixos-laptop" {
    "laptop"
} else {
    "unsupported"
}

env_pattern := "stg|prod"
default_env := "stg"

# build qcow2 image for the baseline vm
[arg('output', long)]
[arg('copy_to_deploy_dir', long="no-copy", value="0")]
[group('homelab')]
build-vm-image output="result" copy_to_deploy_dir="1":
    nix build -o "{{ output }}" .#nixosConfigurations.vm-base.config.system.build.images.qemu
    @if [ {{ copy_to_deploy_dir }} -eq 1 ]; then \
        cp {{ output }}/nixos*.qcow2 homelab/deploy/base.qcow2; \
        chmod 0600 homelab/deploy/base.qcow2; \
    fi

# list all declared nodes for a given environment
[arg('env', long, pattern=env_pattern)]
[group('homelab')]
ls-nodes env=default_env:
    #!/bin/sh

    env_dir="./homelab/deploy/{{ env }}"

    # FIXME: filter non-nixos nodes
    if ! nodes=$(nix eval --json --file "${env_dir}/inventory.nix" --apply 'builtins.attrNames' nodes | jq -r '.[]'); then
        exit 1
    fi

    printf '%s\n' $nodes

# build tofu infrastructure configuration (config.json)
[arg('env', long, pattern=env_pattern)]
[group('homelab')]
build-tf-config env=default_env:
    #!/bin/sh
    tf_path="homelab/deploy/{{ env }}/tf"

    nix build -o ${tf_path}/config.tf.json.tmp .#infra.{{ env }}.tf || exit 1
    cp ${tf_path}/config.tf.json.tmp ${tf_path}/config.tf.json || exit 1
    chmod 0600 ${tf_path}/config.tf.json || exit 1
    rm ${tf_path}/config.tf.json.tmp || exit 1

# run opentofu commands within a given environment
[arg('env', long, pattern=env_pattern)]
[group('homelab')]
tf env=default_env +ARGS: (build-tf-config env)
    tofu -chdir=homelab/deploy/{{ env }}/tf {{ ARGS }}

# deploy infra changes for a given environment (tf + colmena)
[arg('env', long, pattern=env_pattern)]
[arg('ssh_key_path', long)]
[group('homelab')]
deploy env=default_env ssh_key_path="~/.ssh/keys/vm": (build-tf-config env)
    tofu -chdir=homelab/deploy/{{ env }}/tf apply
    cd homelab/deploy/{{ env }}/secrets && agenix -i {{ ssh_key_path }} --rekey
    colmena apply --config homelab/deploy/{{ env }}/hive.nix

# fetch credentials and output env vars with tokens for bash eval
[arg('env', long, pattern=env_pattern)]
[group('homelab')]
auth env=default_env:
    #!/bin/sh

    if [ {{env}} != "prod" ]; then
        printf 'auth is supported for prod only\n'
        exit 1
    fi

    PROXMOX_TOKEN=$(op read op://homelab/proxmox/api_token) || exit 1
    UNIFI_TOKEN=$(op read "op://homelab/UCG MAX/api_token") || exit 1

    printf 'export TF_VAR_proxmox_api_token="%s"\n' "$PROXMOX_TOKEN"
    printf 'export TF_VAR_unifi_api_token="%s"\n' "$UNIFI_TOKEN"

# switch to new nixos configuration on the current host
switch config=default_switch_config:
    #!/bin/sh

    if [ "{{ config }}" = "unsupported" ]; then
        echo "Unsupported hostname: {{ host }}. Aborting"
        exit 1
    fi
    sudo nixos-rebuild switch --flake .#{{ config }}

# update nixpkgs lock for homelab nodes
[group('homelab')]
update-homelab:
    #!/bin/sh

    branch_name="chore/update-homelab-nixpkgs-revision-$(date +%s)"
    git checkout -b "$branch_name" || exit $?
    trap '[ $? -ne 0 ] && git checkout main && git branch -D $branch_name' EXIT

    update_revision() {
        dep_name="$1"

        prev=$(jq ".nodes.${dep_name}.locked.rev[:7]" flake.lock) || exit $?
        nix flake update "$dep_name" || exit $?
        final=$(jq ".nodes.${dep_name}.locked.rev[:7]" flake.lock) || exit $?

        # return if no changes
        [ -z "$(git status --porcelain)" ] && return

        git add flake.lock || exit $?
        git commit -m "chore: updated ${dep_name} revision (${prev} -> ${final})" || exit $?
    }

    update_revision nixpkgs
    update_revision colmena
    update_revision terranix
    update_revision agenix

    if git diff --quiet main; then
        printf 'No updates available, removing the %s branch' "$branch_name" || exit $?
        git checkout main || exit $?
        git branch -D "$branch_name" || exit $?
    fi


# update nixpkgs-unstable and home-manager locks
update-pc:
    #!/bin/sh

    branch_name="chore/update-pc-flake-lock-revisions-$(date +%s)"
    git checkout -b "$branch_name" || exit 1
    trap '[ $? -ne 0 ] && git checkout main && git branch -D $branch_name' EXIT

    # nixpkgs
    prev=$(jq '.nodes["nixpkgs-unstable"].locked.rev[:7]' flake.lock) || exit 1
    nix flake update nixpkgs-unstable || exit 1
    final=$(jq '.nodes["nixpkgs-unstable"].locked.rev[:7]' flake.lock) || exit 1

    git add flake.lock || exit 1
    git commit -m "chore: updated nixpkgs-unstable revision ($prev -> $final)" || exit 1

    # home-manager
    prev=$(jq '.nodes["home-manager"].locked.rev[:7]' flake.lock) || exit 1
    nix flake update home-manager || exit 1
    final=$(jq '.nodes.["home-manager"].locked.rev[:7]' flake.lock) || exit 1

    git add flake.lock || exit 1
    git commit -m "chore: updated home-manager revision ($prev -> $final)" || exit 1
