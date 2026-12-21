# sysexts

[systemd-sysext](https://www.freedesktop.org/software/systemd/man/latest/systemd-sysext.html) images for hosts built
from [bootc-images](https://github.com/defrostediceman/bootc-images). Each lives in its own folder.

## nvidia

The NVIDIA driver for one kernel of `ghcr.io/defrostediceman/fedora-bootc:45`, as
`nvidia-<kernel>-<hash>-x86-64.raw`. The hash covers everything in [nvidia/](nvidia), so a change of driver gets
a new image even on the same kernel.

| What | Version |
|---|---|
| [nvdriver](https://github.com/nvdriver/nvdriver), the default driver | 0.4.0 |
| NVIDIA's open kernel modules, the fallback | 620.73.04 |
| NVIDIA's userspace & GSP firmware, unchanged from its `.run` | 620.73.04 |
| Ada boot firmware, taken from NVIDIA's kernel object | 580.178.04 |

- **Modules:** the image's `modules.dep` covers all of `/usr/lib/modules/<kernel>`, made from the base's modules
  and these. A host image with other modules of its own would lose them while the sysext is merged.
- **Choosing the driver:** `/usr/lib/modprobe.d/nvidia-driver.conf` links to `nvdriver.conf`. To use NVIDIA's
  modules, link `/run/modprobe.d/nvidia-driver.conf` (or `/etc/modprobe.d/`) to
  `/usr/share/nvidia-sysext/nvidia-open.conf` before udev starts.
- **At boot:** merge it in the initramfs, so udev finds the modules: its rule loads the driver for an NVIDIA
  display controller. `nvidia-driver-wait` holds the display manager until udev is done. `nvdriver-devnodes` gives
  nvdriver's device nodes NVIDIA's names. `nvidia-cdi` writes `/etc/cdi/nvidia.yaml` when the host has `nvidia-ctk`
  (and Python with PyYAML for nvdriver).
- **Not in it:** `/etc` cannot be in a sysext. OpenCL reads `/etc/OpenCL/vendors/nvidia.icd`, which the host
  provides (`libnvidia-opencl.so.1`).

### Secure Boot

The modules are signed with the module signing key. Enrol its certificate as a MOK on each host once, then
approve it in MokManager at the next boot:

```bash
run0 mokutil --import mok.der
```

See [shim's MOK documentation](https://github.com/rhboot/shim/blob/main/MokVars.txt) for how MOKs work.

## Building

```bash
just nvidia            # build, pack & check into dist/; BASE= picks another base image
```

Pull requests sign the modules with a key made for the run. Releases come from the shared
[release workflow](https://github.com/defrostediceman/actions#releases).

## License

[Apache-2.0](LICENSE). NVIDIA's files keep NVIDIA's licence.
