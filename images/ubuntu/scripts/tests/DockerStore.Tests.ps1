Import-Module "$PSScriptRoot/../helpers/Common.Helpers.psm1"

# Temporary validation for https://github.com/actions/runner-images/pull/15607 (not part of the PR)
$classicConfigured = (Test-Path /etc/docker/daemon.json) -and ((Get-Content /etc/docker/daemon.json -Raw) -match 'containerd-snapshotter')
$hasPreloads = -not (Test-IsUbuntu22)

Describe "DockerStore" {
    BeforeAll {
        $script:img = "mcr.microsoft.com/mirror/docker/library/alpine:3.16"
        $script:work = (& mktemp -d)
        $script:preloaded = @(
            "ghcr.io/dependabot/dependabot-updater-core:latest",
            "ghcr.io/github/gh-aw-mcpg:latest",
            "ghcr.io/github/gh-aw-firewall/agent:latest",
            "ghcr.io/github/gh-aw-firewall/api-proxy:latest",
            "ghcr.io/github/gh-aw-firewall/squid:latest",
            "ghcr.io/github/github-mcp-server:latest"
        )

        function Invoke-Docker {
            $out = & sudo docker @args 2>&1
            [pscustomobject]@{ Out = ($out -join "`n"); Code = $LASTEXITCODE }
        }

        function Wait-Docker {
            for ($i = 0; $i -lt 30; $i++) {
                & sudo docker info *> $null
                if ($LASTEXITCODE -eq 0) { return }
                Start-Sleep -Seconds 2
            }
            throw "Docker daemon did not come up"
        }

        function Get-Snapshot {
            $info = (Invoke-Docker info --format '{{.Driver}}|{{json .DriverStatus}}').Out
            $visible = @($preloaded + $img | Where-Object { (Invoke-Docker image inspect $_).Code -eq 0 }).Count
            "driver|status=$info; visible images=$visible of $($preloaded.Count + 1)"
        }

        $script:originalConfig = if (Test-Path /etc/docker/daemon.json) { Get-Content /etc/docker/daemon.json -Raw } else { $null }
        (Invoke-Docker pull $img).Code | Should -Be 0
    }

    AfterAll {
        if ($null -ne $originalConfig) {
            $originalConfig | sudo tee /etc/docker/daemon.json | Out-Null
        } else {
            sudo rm -f /etc/docker/daemon.json
        }
        sudo systemctl restart docker
        Wait-Docker
        Invoke-Docker rmi -f "store-validation:build" "store-validation:buildx" "store-validation:compose" | Out-Null
        Remove-Item -Recurse -Force $work -ErrorAction SilentlyContinue
    }

    It "daemon.json disables the containerd snapshotter" -Skip:(-not $classicConfigured) {
        $config = Get-Content /etc/docker/daemon.json -Raw | ConvertFrom-Json
        $config.features.'containerd-snapshotter' | Should -Be $false
    }

    It "docker reports overlay2 and no containerd snapshotter" -Skip:(-not $classicConfigured) {
        (Invoke-Docker info --format '{{.Driver}}').Out | Should -Be "overlay2"
        (Invoke-Docker info --format '{{json .DriverStatus}}').Out | Should -Not -Match "io.containerd.snapshotter"
        (Invoke-Docker info --format '{{.Driver}}').Out | Should -Not -Be "overlayfs"
    }

    It "preloaded images are visible and stored in overlay2" -Skip:(-not ($classicConfigured -and $hasPreloads)) {
        foreach ($name in $preloaded) {
            (Invoke-Docker image inspect $name).Code | Should -Be 0 -Because $name
            (Invoke-Docker image inspect $name --format '{{.GraphDriver.Name}}').Out | Should -Be "overlay2" -Because $name
        }
    }

    It "pulled image runs and is stored in overlay2" {
        (Invoke-Docker run --rm $img echo ok).Out | Should -Be "ok"
        if ($classicConfigured) {
            (Invoke-Docker image inspect $img --format '{{.GraphDriver.Name}}').Out | Should -Be "overlay2"
        }
    }

    It "docker build works" {
        Set-Content "$work/Dockerfile" "FROM $img`nRUN echo built > /marker`nCMD [`"cat`", `"/marker`"]"
        (Invoke-Docker build -t store-validation:build $work).Code | Should -Be 0
        (Invoke-Docker run --rm store-validation:build).Out | Should -Be "built"
    }

    It "docker buildx build --load works" {
        (Invoke-Docker buildx build --load -t store-validation:buildx $work).Code | Should -Be 0
        (Invoke-Docker run --rm store-validation:buildx).Out | Should -Be "built"
    }

    It "docker save and load round trip works" {
        (Invoke-Docker save -o "$work/img.tar" store-validation:build).Code | Should -Be 0
        (Invoke-Docker rmi -f store-validation:build).Code | Should -Be 0
        (Invoke-Docker load -i "$work/img.tar").Code | Should -Be 0
        (Invoke-Docker run --rm store-validation:build).Out | Should -Be "built"
    }

    It "docker compose works" {
        Set-Content "$work/compose.yml" "services:`n  t:`n    image: store-validation:build`n"
        (Invoke-Docker compose -f "$work/compose.yml" run --rm -T t).Out | Should -Match "built"
        (Invoke-Docker compose -f "$work/compose.yml" down).Code | Should -Be 0
    }

    It "pulling an image for the other architecture works" {
        $other = if (Test-IsArm64) { "linux/amd64" } else { "linux/arm64" }
        $pull = Invoke-Docker pull --platform $other $img
        $pull.Code | Should -Be 0
        Write-Host "VALIDATION other-arch pull ($other): $($pull.Out -replace "`n", ' | ')"
    }

    It "container has outbound network access (informational)" {
        $r = Invoke-Docker run --rm $img wget -q -O /dev/null https://github.com
        Write-Host "VALIDATION container egress exit code: $($r.Code) $($r.Out)"
    }

    It "multi-platform --load behavior (informational)" {
        $r = Invoke-Docker buildx build --platform linux/amd64,linux/arm64 --load -t store-validation:multi $work
        Write-Host "VALIDATION multi-platform --load exit code: $($r.Code); output: $(($r.Out -split "`n" | Select-Object -Last 3) -join ' | ')"
    }

    It "docker save format (informational)" {
        $files = (& tar -tf "$work/img.tar") -join ','
        Write-Host "VALIDATION docker save tar entries: $files"
    }

    It "disk usage (informational)" {
        Write-Host "VALIDATION df: $((& df -m / | Select-Object -Last 1))"
        Write-Host "VALIDATION du /var/lib/docker, /var/lib/containerd (MB): $((& sudo du -sm /var/lib/docker /var/lib/containerd) -join ' ; ')"
        Write-Host "VALIDATION docker system df:`n$((Invoke-Docker system df).Out)"
        Write-Host "VALIDATION images:`n$((Invoke-Docker images --format '{{.Repository}}:{{.Tag}} {{.Size}}').Out)"
    }

    It "daemon.json with dns merged with the image setting keeps the classic store" -Skip:(-not $classicConfigured) {
        '{"features": {"containerd-snapshotter": false}, "dns": ["168.63.129.16"]}' | sudo tee /etc/docker/daemon.json | Out-Null
        sudo systemctl restart docker
        Wait-Docker
        (Invoke-Docker info --format '{{.Driver}}').Out | Should -Be "overlay2"
        (Invoke-Docker image inspect $img).Code | Should -Be 0
        (Invoke-Docker run --rm $img echo ok).Out | Should -Be "ok"
        if ($hasPreloads) { (Invoke-Docker image inspect "ghcr.io/github/github-mcp-server:latest").Code | Should -Be 0 }
    }

    It "daemon.json overwritten with only dns (informational)" {
        '{"dns": ["168.63.129.16"]}' | sudo tee /etc/docker/daemon.json | Out-Null
        sudo systemctl restart docker
        Wait-Docker
        Write-Host "VALIDATION after overwriting daemon.json with dns only: $(Get-Snapshot)"
        $r = Invoke-Docker pull $img
        Write-Host "VALIDATION pull after overwrite exit code: $($r.Code)"
        Write-Host "VALIDATION run after overwrite: $((Invoke-Docker run --rm $img echo ok).Out)"
    }

    It "original configuration is restored and works" {
        if ($null -ne $originalConfig) {
            $originalConfig | sudo tee /etc/docker/daemon.json | Out-Null
        } else {
            sudo rm -f /etc/docker/daemon.json
        }
        sudo systemctl restart docker
        Wait-Docker
        Write-Host "VALIDATION restored state: $(Get-Snapshot)"
        if ($classicConfigured) {
            (Invoke-Docker info --format '{{.Driver}}').Out | Should -Be "overlay2"
        }
        (Invoke-Docker run --rm $img echo ok).Out | Should -Be "ok"
    }
}
