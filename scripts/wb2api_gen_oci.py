#!/usr/bin/env python3
"""生成 Unikraft OCI artifacts（config/manifest/index/rootfs.tar）。

用法: wb2api_gen_oci.py <initrd> <prev_config.json> <tag> <outdir>
输出: outdir/{rootfs.tar,cfg.json,man.json,idx.json,info.json}
"""
import hashlib
import io
import json
import os
import sys
import tarfile

KERNEL = "sha256:e96d9f3da6b9d83eb4908d219f1cf8298cb12a7badb08da4eaef6268344c9480"
KERNEL_SIZE = 44689408
CREATED = "2026-01-01T00:00:00.000000000+08:00"


def build_tar(path):
    buf = io.BytesIO()
    with tarfile.open(fileobj=buf, mode="w", format=tarfile.GNU_FORMAT) as tf:
        ti = tarfile.TarInfo("unikraft/bin/initrd")
        data = open(path, "rb").read()
        ti.size = len(data)
        ti.mode = 0o644
        ti.mtime = 1767200000
        tf.addfile(ti, io.BytesIO(data))
    return buf.getvalue()


def main():
    initrd, prev_cfg, tag, outdir = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]
    os.makedirs(outdir, exist_ok=True)

    cfg = json.load(open(prev_cfg))
    rootfs_tar = build_tar(initrd)
    rf_digest = "sha256:" + hashlib.sha256(rootfs_tar).hexdigest()
    open(os.path.join(outdir, "rootfs.tar"), "wb").write(rootfs_tar)

    cfg["created"] = CREATED
    cfg["rootfs"]["diff_ids"] = [KERNEL, rf_digest]
    cfg_bytes = json.dumps(cfg, separators=(",", ":")).encode()
    open(os.path.join(outdir, "cfg.json"), "wb").write(cfg_bytes)
    cfg_digest = "sha256:" + hashlib.sha256(cfg_bytes).hexdigest()

    man = {
        "schemaVersion": 2,
        "mediaType": "application/vnd.oci.image.manifest.v1+json",
        "config": {
            "mediaType": "application/vnd.oci.image.config.v1+json",
            "digest": cfg_digest,
            "size": len(cfg_bytes),
        },
        "layers": [
            {
                "mediaType": "application/vnd.oci.image.layer.v1.tar",
                "digest": KERNEL,
                "size": KERNEL_SIZE,
                "annotations": {"org.unikraft.kernel.image": "/unikraft/bin/kernel"},
            },
            {
                "mediaType": "application/vnd.oci.image.layer.v1.tar",
                "digest": rf_digest,
                "size": len(rootfs_tar),
                "annotations": {"org.unikraft.kernel.initrd": "/unikraft/bin/initrd"},
            },
        ],
        "annotations": {"org.opencontainers.image.created": CREATED},
    }
    man_bytes = json.dumps(man, separators=(",", ":")).encode()
    open(os.path.join(outdir, "man.json"), "wb").write(man_bytes)
    man_digest = "sha256:" + hashlib.sha256(man_bytes).hexdigest()

    platform = {
        "architecture": "x86_64",
        "os": "kraftcloud",
        "os.features": [
            "CONFIG_ARCH_X86_64=y",
            "CONFIG_EROFS_FS=y",
            "CONFIG_KVM_VMM_FIRECRACKER=y",
            "CONFIG_PLAT_KVM=y",
            "CONFIG_UKP_FEATURES=1111111",
            "KERNEL_VCS_COMMIT=6c694f7043f6077aa19e8a3b6ae203a5820c60de",
            "VCS_COMMIT=ac8539b119466b7e496443ec2805492fad0bfce5",
        ],
    }
    idx = {
        "schemaVersion": 2,
        "mediaType": "application/vnd.oci.image.index.v1+json",
        "manifests": [
            {
                "mediaType": "application/vnd.oci.image.manifest.v1+json",
                "digest": man_digest,
                "size": len(man_bytes),
                "annotations": {"org.opencontainers.image.created": CREATED},
                "platform": platform,
            }
        ],
    }
    idx_bytes = json.dumps(idx, separators=(",", ":")).encode()
    open(os.path.join(outdir, "idx.json"), "wb").write(idx_bytes)

    info = {
        "tag": tag,
        "rootfs_digest": rf_digest,
        "rootfs_size": len(rootfs_tar),
        "config_digest": cfg_digest,
        "config_size": len(cfg_bytes),
        "manifest_digest": man_digest,
        "manifest_size": len(man_bytes),
        "kernel_digest": KERNEL,
    }
    json.dump(info, open(os.path.join(outdir, "info.json"), "w"), indent=1)
    print(json.dumps(info))


if __name__ == "__main__":
    main()
