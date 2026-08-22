packer {
  required_plugins {
    tart = {
      version = ">= 1.12.0"
      source  = "github.com/cirruslabs/tart"
    }
  }
}

variable "vm_name" {
  type = string
}

variable "xcode_version" {
  type = list(string)
}

variable "additional_ios_builds" {
  type    = list(string)
  default = []
}

variable "additional_tvos_builds" {
  type    = list(string)
  default = []
}

variable "xcode_components" {
  type        = list(string)
  default     = []
  description = "Additional Xcode components to download."
}

variable "expected_runtimes_file" {
  type        = string
  default     = ""
  description = "Path to file containing expected simulator runtimes. If empty, runtime verification is skipped."
}

variable "disk_size" {
  type    = number
  default = 140
}

variable "disk_free_mb" {
  type    = number
  default = 15000
}

source "tart-cli" "tart" {
  // The workflow sizes the VM before boot; only the guest daemon resizes APFS.
  recovery_partition = "keep"
  vm_name            = var.vm_name
  cpu_count          = 4
  memory_gb          = 8
  headless           = true
  ssh_password       = "admin"
  ssh_username       = "admin"
  ssh_timeout        = "120s"
}

locals {
  // Mirrors WWDRCA_CERTIFICATES in fastlane_core/lib/fastlane_core/cert_checker.rb.
  apple_intermediate_certificates = {
    AppleWWDRCAG2   = "9ed4b3b88c6a339cf1387895bda9ca6ea31a6b5ce9edf7511845923b0c8ac94c"
    AppleWWDRCAG3   = "dcf21878c77f4198e4b4614f03d696d89c66c66008d4244e1b99161aac91601f"
    AppleWWDRCAG4   = "ea4757885538dd8cb59ff4556f676087d83c85e70902c122e42c0808b5bce14c"
    AppleWWDRCAG5   = "53fd008278e5a595fe1e908ae9c5e5675f26243264a5a6438c023e3ce2870760"
    AppleWWDRCAG6   = "bdd4ed6e74691f0c2bfd01be0296197af1379e0418e2d300efa9c3bef642ca30"
    DeveloperIDCA   = "7afc9d01a62f03a2de9637936d4afe68090d2de18d03f29c88cfb0b1ba63587f"
    DeveloperIDG2CA = "f16cd3c54c7f83cea4bf1a3e6a0819c8aaa8e4a1528fd144715f350643d2df3a"
  }

  // Xcode may return 70 after exporting successfully; imports are verified below.
  xcode_install_provisioners = [
    for version in reverse(sort(var.xcode_version)) : {
      inline = [
        "source ~/.zprofile",
        "sudo xcodes install ${version} --experimental-unxip --path /Users/admin/Downloads/Xcode_${version}.xip --select --empty-trash",
        // get selected xcode path, strip /Contents/Developer and move to GitHub compatible locations
        "INSTALLED_PATH=$(xcodes select -p)",
        "CONTENTS_DIR=$(dirname $INSTALLED_PATH)",
        "APP_DIR=$(dirname $CONTENTS_DIR)",
        "sudo mv $APP_DIR /Applications/Xcode_${version}.app",
        "sudo xcode-select -s /Applications/Xcode_${version}.app",
        "xcodebuild -runFirstLaunch",
        "xcodebuild -downloadPlatform iOS -exportPath /tmp/simulator-runtimes || [ $? -eq 70 ]",
        "df -h",
      ]
    }
  ]
}

build {
  sources = ["source.tart-cli.tart"]

  provisioner "shell" {
    // Allow 6 GB for boot/recovery partitions and metadata; Tart uses decimal GB.
    inline = [
      "minimum_kb=${floor((var.disk_size - 6) * 1000000000 / 1024)}",
      "for ((attempt = 0; attempt < 60; attempt++)); do",
      "  size_kb=$(df -k /System/Volumes/Data | awk 'NR == 2 {print $2}')",
      "  [[ $size_kb -ge $minimum_kb ]] && break",
      "  sleep 2",
      "done",
      "[[ $size_kb -ge $minimum_kb ]] || { echo 'APFS did not expand to ${var.disk_size} GB within 120 seconds.' >&2; exit 1; }",
      "source ~/.zprofile",
      "brew install xcodes",
      "brew cleanup",
      "xcodes version",
    ]
  }

  provisioner "file" {
    sources     = [for version in var.xcode_version : "/tmp/Xcode_${version}.xip"]
    destination = "/Users/admin/Downloads/"
  }

  provisioner "shell" {
    inline = [
      "source ~/.zprofile",
      "df -h",
      "mkdir /tmp/simulator-runtimes",
    ]
  }

  // iterate over all Xcode versions and install them
  // select the latest one as the default
  dynamic "provisioner" {
    for_each = local.xcode_install_provisioners
    labels   = ["shell"]
    content {
      inline = provisioner.value.inline
    }
  }

  dynamic "provisioner" {
    for_each = length(var.xcode_version) > 2 ? [2] : []
    labels   = ["shell"]
    content {
      inline = [
        "source ~/.zprofile",
        "sudo xcode-select -s /Applications/Xcode_${var.xcode_version[2]}.app/Contents/Developer",
        "xcodebuild -downloadAllPlatforms -exportPath /tmp/simulator-runtimes || [ $? -eq 70 ]",
      ]
    }
  }

  dynamic "provisioner" {
    for_each = length(var.xcode_version) > 1 ? [1] : []
    labels   = ["shell"]
    content {
      inline = [
        "source ~/.zprofile",
        "sudo xcode-select -s /Applications/Xcode_${var.xcode_version[1]}.app/Contents/Developer",
        "xcodebuild -downloadAllPlatforms -exportPath /tmp/simulator-runtimes || [ $? -eq 70 ]",
      ]
    }
  }

  // Download legacy iOS runtimes before selecting the newest Xcode.
  provisioner "shell" {
    inline = concat(
      ["source ~/.zprofile"],
      [
        for runtime in var.additional_ios_builds : "xcodebuild -downloadPlatform iOS -buildVersion ${runtime} -exportPath /tmp/simulator-runtimes || [ $? -eq 70 ]"
      ]
    )
  }

  provisioner "shell" {
    inline = [
      "source ~/.zprofile",
      "sudo xcode-select -s /Applications/Xcode_${var.xcode_version[0]}.app/Contents/Developer",
      "xcodebuild -downloadAllPlatforms -exportPath /tmp/simulator-runtimes || [ $? -eq 70 ]",
    ]
  }

  provisioner "shell" {
    inline = concat(
      ["source ~/.zprofile"],
      [
        for runtime in var.additional_tvos_builds : "xcodebuild -downloadPlatform tvOS -buildVersion ${runtime} -exportPath /tmp/simulator-runtimes || [ $? -eq 70 ]"
      ]
    )
  }

  provisioner "shell" {
    inline = concat(
      ["source ~/.zprofile"],
      [
        for component in var.xcode_components : "xcodebuild -downloadComponent ${component}"
      ]
    )
  }

  // MobileAsset sources can override imported runtimes after cloning (#391).
  // Keep every export, remove the sources once, then import the saved packages.
  provisioner "shell" {
    inline = [
      "source ~/.zprofile",
      <<-SHELL
        set -euo pipefail
        shopt -s nullglob
        exports=(/tmp/simulator-runtimes/*.exportedBundle /tmp/simulator-runtimes/*.dmg)
        [ "$${#exports[@]}" -gt 0 ]
        xcrun simctl runtime list -j > /tmp/simulator-runtimes/before.json
        if jq -e 'length > 0' /tmp/simulator-runtimes/before.json > /dev/null; then
          sudo xcrun simctl runtime delete all
        fi
        jq -r '.[] | .path | sub("/AssetData(/.*)?$"; "")' /tmp/simulator-runtimes/before.json |
          while IFS= read -r path; do
            [ ! -e "$path" ] || { echo "Runtime source still exists: $path" >&2; exit 1; }
          done
        for runtime in "$${exports[@]}"; do
          # CoreSimulator requires elevated privileges to copy a directory bundle.
          if [[ -d "$runtime" ]]; then
            sudo -n xcodebuild -importPlatform "$runtime"
          else
            xcodebuild -importPlatform "$runtime"
          fi
        done
        xcrun simctl runtime list -j > /tmp/simulator-runtimes/after.json
        jq -e --slurpfile before /tmp/simulator-runtimes/before.json '
          length > 0 and all(.[]; .state == "Ready" and
            (.path | contains("/com_apple_MobileAsset_") | not)) and
          (([$before[0][] | [.platformIdentifier, .build]] -
            [.[] | [.platformIdentifier, .build]]) | length == 0)
        ' /tmp/simulator-runtimes/after.json
        rm -rf /tmp/simulator-runtimes
      SHELL
    ]
  }

  // Copy expected runtimes file if provided
  dynamic "provisioner" {
    for_each = var.expected_runtimes_file != "" ? [1] : []
    labels   = ["file"]
    content {
      source      = var.expected_runtimes_file
      destination = "/Users/admin/runtimes.expected.txt"
    }
  }

  // Verify simulator runtimes match expected list if file was provided
  dynamic "provisioner" {
    for_each = var.expected_runtimes_file != "" ? [1] : []
    labels   = ["shell"]
    content {
      inline = [
        "source ~/.zprofile",
        "xcrun simctl list runtimes > /Users/admin/runtimes.actual.txt",
        // simctl can return runtimes with the same version in either order.
        "LC_ALL=C sort -o /Users/admin/runtimes.actual.txt /Users/admin/runtimes.actual.txt",
        "LC_ALL=C sort -o /Users/admin/runtimes.expected.txt /Users/admin/runtimes.expected.txt",
        "diff -q /Users/admin/runtimes.actual.txt /Users/admin/runtimes.expected.txt || (echo 'Simulator runtimes do not match expected list' && cat /Users/admin/runtimes.actual.txt && exit 1)",
        "rm /Users/admin/runtimes.actual.txt /Users/admin/runtimes.expected.txt"
      ]
    }
  }

  // fastlane match downloads every intermediate missing from the default keychain on each run, so preinstall all of them into the login keychain.
  provisioner "shell" {
    inline = concat(
      ["security unlock-keychain -p admin ~/Library/Keychains/login.keychain-db"],
      flatten([
        for name, sha256 in local.apple_intermediate_certificates : [
          "curl -fsSL -o /tmp/${name}.cer https://www.apple.com/certificateauthority/${name}.cer",
          "echo '${sha256}  /tmp/${name}.cer' | shasum -a 256 -c",
          "security import /tmp/${name}.cer -k ~/Library/Keychains/login.keychain-db",
          "rm /tmp/${name}.cer",
        ]
      ])
    )
  }

  // check there is at least 15GB of free space and fail if not
  provisioner "shell" {
    inline = [
      "source ~/.zprofile",
      "df -h",
      "export FREE_MB=$(df -m | awk '{print $4}' | head -n 2 | tail -n 1)",
      "[[ $FREE_MB -gt ${var.disk_free_mb} ]] && echo OK || exit 1"
    ]
  }

  # Disable apsd[1][2] daemon as it causes high CPU usage after boot
  #
  # [1]: https://iboysoft.com/wiki/apsd-mac.html
  # [2]: https://discussions.apple.com/thread/4459153
  provisioner "shell" {
    inline = [
      "sudo launchctl unload -w /System/Library/LaunchDaemons/com.apple.apsd.plist"
    ]
  }

  # Wait for the "update_dyld_sim_shared_cache" process[1][2] to finish
  # to avoid wasting CPU cycles after boot
  #
  # [1]: https://apple.stackexchange.com/questions/412101/update-dyld-sim-shared-cache-is-taking-up-a-lot-of-memory
  # [2]: https://stackoverflow.com/a/68394101/9316533
  provisioner "shell" {
    inline = [
      "source ~/.zprofile",
      "xcrun simctl runtime dyld_shared_cache update --all || sleep 180",
      "xcrun simctl list -v"
    ]
  }
}
