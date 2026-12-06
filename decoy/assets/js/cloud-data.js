window.CLOUD_SITE = {
  brand: "Cloud Angum",
  shortBrand: "Angum",
  upperBrand: "ANGUM",
  slug: "angum",
  domain: "angum.cloud",
  gwHost: "gw-01.angum.cloud",
  s3Host: "s3.angum.cloud:9000",
  version: "v4.2.0-Gold",
  nginxVer: "1.26.2",
  poolName: "nvme-raidz2-gold",
  driveModel: "Kioxia CM6",
  capacityUsedTB: 18.4,
  capacityTotalTB: 48.0,
  baseIops: 84200,
  baseBwGbps: 14.8,
  regions: ["eu-west-1 (Frankfurt)", "eu-north-1 (Stockholm)", "eu-central-1 (Zurich)"],
  chartColors: {
    tx: "#fbbf24",
    txFill: "rgba(251, 191, 36, 0.32)",
    rx: "#ea580c",
    iops: "#f97316",
    iopsFill: "rgba(249, 115, 22, 0.30)",
    grid: "rgba(251, 191, 36, 0.08)"
  },
  svgPaths: {
    rack: "/assets/svg/rack-42u.svg",
    crypto: "/assets/svg/kms-vault.svg",
    mesh: "/assets/svg/geo-raft.svg"
  }
};

window.CLOUD_VFS = {
  "/pub": {
    type: "dir",
    children: [
      { name: "docs", type: "dir", path: "/pub/docs", size: 0, date: "2026-11-18 14:20", perms: "drwxr-xr-x" },
      { name: "media", type: "dir", path: "/pub/media", size: 0, date: "2026-11-19 09:15", perms: "drwxr-xr-x" },
      { name: "releases", type: "dir", path: "/pub/releases", size: 0, date: "2026-11-28 18:42", perms: "drwxr-xr-x" },
      { name: "configs", type: "dir", path: "/pub/configs", size: 0, date: "2026-11-22 11:05", perms: "drwxr-xr-x" },
      {
        name: "README_ANGUM.md",
        type: "file",
        size: 2480,
        date: "2026-11-28 12:00",
        perms: "-rw-r--r--",
        sha256: "8f434346648f6b96df89dda901c5176b10a6d83961dd3c1ac88b59b2dc327aa4",
        content: "# Cloud Angum Enterprise Storage Gateway (v4.2.0-Gold)\n\nWelcome to the public artifact mirror for Cloud Angum.\n\n## Directory Layout (/pub/)\n- /pub/docs/     — Architecture whitepapers, SLA specifications, and network topology.\n- /pub/media/    — Vector CAD blueprints, KMS diagrams, and Raft replication meshes.\n- /pub/releases/ — Signed stable builds of angum-cli and sync agents.\n- /pub/configs/  — Reference profiles for NGINX Edge, ZFS tuning, and S3 policies.\n\n## Security Policy\nThis gateway node runs in strict read-only isolation. All public releases are signed with Ed25519 keys."
      },
      {
        name: "SHA256SUMS.txt",
        type: "file",
        size: 1120,
        date: "2026-11-28 18:45",
        perms: "-rw-r--r--",
        sha256: "4b227777d4dd1fc61c6f884f48641d02b4d121d3fd328cb08b5531fcacdabf8a",
        content: "8f434346648f6b96df89dda901c5176b10a6d83961dd3c1ac88b59b2dc327aa4  /pub/README_ANGUM.md\n9c1185a5c5e9fc54612808977ee8f548b2258d31e7521d7e0c216e118b6202a1  /pub/releases/angum-cli-v4.2.0-linux-amd64.tar.gz\n3a7bd3e2360a3d29eea436fcfb7e44c735d117c42d1c1835420b6b9942dd4f1b  /pub/releases/angum-agent-v4.2.0-darwin-arm64.pkg\n7d865e959b2466918c9863afca942d0fb89d7c9ac0c99bafc3749504ded97730  /pub/configs/nginx-angum-edge.conf\n1f3870be274f6c49b3e31a0c6728957f33490811159482012938491029384910  /pub/docs/SLA-Enterprise-2026.json"
      }
    ]
  },
  "/pub/docs": {
    type: "dir",
    children: [
      {
        name: "Architecture_Whitepaper_EN.md",
        type: "file",
        size: 14820,
        date: "2026-11-18 14:20",
        perms: "-rw-r--r--",
        sha256: "a1b2c3d4e5f60718293a4b5c6d7e8f901a2b3c4d5e6f708192a3b4c5d6e7f809",
        content: "# Cloud Angum Cluster Architecture v4.2\n\n## 1. NVMe-oF Storage Layer\nEach storage node houses 24x Kioxia CM6 Enterprise NVMe PCIe 4.0 drives in a ZFS RAID-Z2 pool with dedicated Optane ZIL SLOG.\n\n## 2. Cryptographic Boundary\nAll blocks undergo hardware-accelerated AES-256-GCM envelope encryption prior to disk flush. Master DEKs rotate every 24 hours via KMIP HSM.\n\n## 3. Interconnect Fabric\nCross-node replication operates over dual 100GbE RoCEv2 RDMA links with zero-copy kernel bypass."
      },
      {
        name: "SLA-Enterprise-2026.json",
        type: "file",
        size: 3410,
        date: "2026-11-16 10:12",
        perms: "-rw-r--r--",
        sha256: "1f3870be274f6c49b3e31a0c6728957f33490811159482012938491029384910",
        content: JSON.stringify({
          service: "Cloud Angum Enterprise Storage",
          version: "v4.2.0-Gold",
          uptime_guarantee_percent: 99.995,
          rpo_seconds: 0,
          rto_seconds: 15,
          encryption: "AES-256-GCM Hardware Accelerated",
          regions: ["eu-west-1 (Frankfurt)", "eu-north-1 (Stockholm)", "eu-central-1 (Zurich)"],
          support_tier: "24/7 Dedicated SecOps Engineering"
        }, null, 2)
      }
    ]
  },
  "/pub/media": {
    type: "dir",
    children: [
      { name: "angum-rack-42u-blueprint.svg", type: "svg-media", mediaKey: "rack", size: 48920, date: "2026-11-19 09:15", perms: "-rw-r--r--", sha256: "b45cffe084dd3d20d928bee85e7b0f2189234719823749812374981273498123" },
      { name: "kms-envelope-encryption-spec.svg", type: "svg-media", mediaKey: "crypto", size: 36400, date: "2026-11-19 09:14", perms: "-rw-r--r--", sha256: "c78dffe084dd3d20d928bee85e7b0f2189234719823749812374981273498991" },
      { name: "geo-raft-replication-topology.svg", type: "svg-media", mediaKey: "mesh", size: 41250, date: "2026-11-19 09:10", perms: "-rw-r--r--", sha256: "d91effe084dd3d20d928bee85e7b0f2189234719823749812374981273497742" }
    ]
  },
  "/pub/releases": {
    type: "dir",
    children: [
      {
        name: "angum-cli-v4.2.0-linux-amd64.tar.gz",
        type: "binary",
        size: 18452900,
        date: "2026-11-28 18:42",
        perms: "-rwxr-xr-x",
        sha256: "9c1185a5c5e9fc54612808977ee8f548b2258d31e7521d7e0c216e118b6202a1",
        content: "#!/bin/sh\n# Cloud Angum CLI v4.2.0 Release Manifest\n# Target: linux-amd64 (glibc 2.35+)\necho \"Cloud Angum Storage CLI v4.2.0-Gold\""
      },
      {
        name: "angum-agent-v4.2.0-darwin-arm64.pkg",
        type: "binary",
        size: 24110400,
        date: "2026-11-28 18:40",
        perms: "-rw-r--r--",
        sha256: "3a7bd3e2360a3d29eea436fcfb7e44c735d117c42d1c1835420b6b9942dd4f1b",
        content: "PACKAGE_MANIFEST: Cloud Angum macOS Apple Silicon Sync Agent v4.2.0"
      },
      {
        name: "angum-s3-sync-windows-x64.msi",
        type: "binary",
        size: 29840120,
        date: "2026-11-27 21:10",
        perms: "-rw-r--r--",
        sha256: "5e884898da28047151d0e56f8dc6292773603d0d6aabbdd62a11ef721d1542d8",
        content: "MSI_HEADER: Cloud Angum Windows Enterprise WebDAV & S3 Drive Mapper v4.2.0"
      }
    ]
  },
  "/pub/configs": {
    type: "dir",
    children: [
      {
        name: "nginx-angum-edge.conf",
        type: "file",
        size: 1940,
        date: "2026-11-22 11:05",
        perms: "-rw-r--r--",
        sha256: "7d865e959b2466918c9863afca942d0fb89d7c9ac0c99bafc3749504ded97730",
        content: "# Cloud Angum Edge Gateway NGINX Configuration\nworker_processes auto;\nworker_rlimit_nofile 65535;\n\nhttp {\n    server_tokens off;\n    ssl_protocols TLSv1.3;\n\n    upstream angum_nvme_pool {\n        zone angum_pool 64k;\n        server 10.40.0.11:9000 max_fails=2 fail_timeout=5s;\n        server 10.40.0.12:9000 max_fails=2 fail_timeout=5s;\n        keepalive 128;\n    }\n\n    server {\n        listen 443 ssl http2;\n        server_name gw-01.angum.cloud;\n        add_header Strict-Transport-Security \"max-age=63072000; includeSubDomains; preload\" always;\n        add_header X-Angum-Node \"edge-eu-01\" always;\n    }\n}"
      },
      {
        name: "zfs-pool-tuning.conf",
        type: "file",
        size: 1290,
        date: "2026-11-15 08:30",
        perms: "-rw-r--r--",
        sha256: "f2ca1bb6c7e907d06dafe4687e579fce76b37e4e93b7605022da52e6ccc26fd2",
        content: "# ZFS Kernel Module Parameters for Cloud Angum NVMe Pool\noptions zfs zfs_arc_max=137438953472\noptions zfs zfs_vdev_async_write_active_max_dirty_percent=70\noptions zfs zfs_txg_timeout=5\noptions zfs zfs_compressed_arc_enabled=1"
      }
    ]
  }
};

window.CLOUD_NODES = [
  { id: "node-01.angum.cloud", role: "PRIMARY / ZFS LEADER", disks: "24/24 OK", temp: "36°C", load: "34%", status: "ONLINE" },
  { id: "node-02.angum.cloud", role: "HOT REPLICA / S3", disks: "24/24 OK", temp: "38°C", load: "41%", status: "ONLINE" },
  { id: "node-03.angum.cloud", role: "HOT REPLICA / S3", disks: "24/24 OK", temp: "35°C", load: "29%", status: "ONLINE" },
  { id: "node-04.angum.cloud", role: "WEBDAV / EDGE GATEWAY", disks: "16/16 OK", temp: "34°C", load: "22%", status: "ONLINE" },
  { id: "node-05.angum.cloud", role: "IMMUTABLE WORM VAULT", disks: "36/36 OK", temp: "31°C", load: "15%", status: "ONLINE" },
  { id: "node-06.angum.cloud", role: "KMS / RAFT ARBITER", disks: "8/8 OK", temp: "33°C", load: "12%", status: "ONLINE" }
];
