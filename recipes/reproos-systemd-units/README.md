# ReproOS systemd unit fragments (B3)

These unit fragments wire `reproos-rebuild`'s plan-apply-record-confirm
loop into systemd. They are referenced by the
`ReproOS-Generations-And-Foreign-Packages.milestones.org` campaign
spec, **B3** milestone, P4 deliverable.

## `reproos-confirm-generation.service`

Runs **after** `multi-user.target` has been reached. If a
`<state>/staged-next` file is present, the unit calls
`reproos-rebuild confirm`, which:

1. Reads the staged generation number from `<state>/staged-next`, and the
   number of the generation that booted from the kernel command line.
   Every GRUB entry that `reproos-rebuild` writes carries
   `reproos.generation=<N>`.
2. If they are the same, atomically rotates `<state>/current` (symlink on
   POSIX, `current.txt` on Windows) to point at the staged generation's
   directory, and removes `<state>/staged-next`.

If another generation booted, the staged one is never promoted. Usually it
failed before userspace and GRUB fell back; somebody may also have picked
another entry in the menu. `confirm` marks it
(`<state>/generations/<N>/did-not-boot`, shown by `reproos-rebuild list`),
points GRUB's default back at the confirmed generation, removes
`staged-next` and exits with 7, so the unit shows as failed.
`reproos-rebuild switch <N> --force-reboot` stages it for another try.

These cases change nothing:

- The system has not rebooted since the generation was staged
  (`<state>/staged-next.boot-id` names the running boot): exit 0.
- The boot menu does not start the staged generation by default, so it had
  no chance to boot: exit 7. `confirm` reads the menu in `/boot` unless
  `--boot-dir` names another folder. `apply` writes it to `<state>/boot`
  unless `--boot-dir` names another folder, and warns that GRUB does not
  read it there.
- Nothing says which generation booted, or another one did and it is not
  recorded in which boot the staging happened: exit 7. This is the first
  boot after an upgrade, if a `reproos-rebuild` that wrote neither had staged
  the generation.

After an exit with 7, `switch <N> --force-reboot` writes everything anew.
It refuses with 8 while a recorded generation has no real kernel or
initramfs. `switch` to the confirmed generation drops the staged one and is
never refused.

If the unit never runs (because the boot failed before
`multi-user.target`), the staged-next file is left in place, and the
staged generation stays GRUB's default. GRUB's `boot-prev` entry takes
over when the default entry cannot be loaded; it starts the newest other
generation. For a boot that gets as far as systemd, the watchdog below
restores the default.

Install path: `/etc/systemd/system/reproos-confirm-generation.service`.

## `reproos-boot-once-watchdog.service`

Polls `systemctl is-active multi-user.target` every 2 s for up to 60 s.
If the target is not reached within the budget, the watchdog calls
`reproos-rebuild watchdog --deadline 60`, which:

1. Clears `<state>/staged-next` (the staged generation is declared
   failed).
2. Rewrites `grub.cfg` so the default entry points back at the
   previously-confirmed generation.
3. Triggers `/sbin/reboot`. The next boot loads the rolled-back
   generation.

`watchdog` changes nothing and exits with 8 if the new menu would name a
file that is no kernel or no initramfs. `apply` records placeholders
instead of kernels today, so this is what happens for every generation it
records. The unit reboots only if `watchdog` succeeds, otherwise it fails:
after a refusal the menu is unchanged, and the same boot would follow.

If `multi-user.target` reaches `active` before the deadline, the
watchdog exits cleanly without invoking the rollback.

Install path:
`/etc/systemd/system/reproos-boot-once-watchdog.service`.

## Wiring in a ReproOS image

The R9 ISO recipe ships these units in
`/etc/systemd/system/multi-user.target.wants/` (enabled by default).
The `apps/reproos-rebuild` binary lives at `/usr/local/bin/reproos-rebuild`.

## Local-test caveat

Real boot validation runs through `gosti` (Hyper-V Gen-2 UEFI).
The B3 P5 integration tests **simulate** the boot path by invoking
`reproos-rebuild confirm` / `reproos-rebuild watchdog` directly; a
real reboot test is part of Phase D's `t_d1_boot_reproos_mvp.nim`.
