# Rufus Windows 11 setup wrapper

These files come unchanged from Rufus 4.16 (`res/setup/`), © Pete Batard, GPLv3: https://github.com/pbatard/rufus/tree/master/res/setup

On Windows 11 24H2 and later, when the hardware-requirement bypass is selected, Stickler does what Rufus does:
- it renames the ISO's `setup.exe` to `setup.dll`;
- it adds `setup_x64.exe` (or `setup_arm64.exe`) as the new `setup.exe`.

The wrapper only matters for **in-place upgrades**, when someone runs `setup.exe` from inside an existing Windows. It is not used when booting from the USB drive. `readme.txt` is Rufus' own explanation, and `setup.c` is the source code of the executables.
