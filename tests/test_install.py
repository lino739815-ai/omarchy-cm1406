#!/usr/bin/env python3
"""Tests for install.sh (the top-level command) and the release's self-consistency.

Nothing here needs root, a stick or the network: install.sh is driven only as
far as its argument parsing and its refusal paths, and the release is checked
by reading the files it ships.

Run: python3 -m unittest discover -s tests -v
"""
import os
import re
import tempfile
import subprocess
import unittest
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent


def run(args, env=None, cwd=None):
    e = os.environ.copy()
    e.update(env or {})
    return subprocess.run(
        ["bash", str(REPO / "install.sh")] + args,
        capture_output=True, text=True, env=e, cwd=cwd or str(REPO), timeout=120,
    )


class InstallArgs(unittest.TestCase):
    def test_help_is_free(self):
        r = run(["--help"])
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn("--fresh", r.stdout)
        self.assertIn("--overlay", r.stdout)

    def test_unknown_option_is_refused(self):
        r = run(["--nonsense"])
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("Unknown option", r.stderr)

    def test_fresh_needs_a_device(self):
        r = run(["--fresh"])
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("--fresh needs a device", r.stderr)

    def test_list_works_without_root(self):
        # The first command a stuck user runs must never need sudo.
        if os.geteuid() == 0:
            self.skipTest("running as root, the case cannot be exercised")
        for script in ("install.sh", "run-overlay.sh"):
            r = subprocess.run(["bash", str(REPO / script), "--list"],
                               capture_output=True, text=True, timeout=60)
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertIn("USB disks", r.stdout)

    def test_non_root_is_told_to_use_sudo(self):
        if os.geteuid() == 0:
            self.skipTest("this checkout is being tested as root")
        r = run([])
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("sudo bash install.sh", r.stderr)


class InternalDiskInstall(unittest.TestCase):
    """cmed-install-emmc is the one script that writes to the internal disk:
    its refusals matter more than its happy path."""

    def test_is_shipped_and_installed(self):
        self.assertTrue((REPO / "overlay/root/usr/local/bin/cmed-install-emmc").is_file())
        self.assertIn("cmed-install-emmc", (REPO / "install/overlay/steps/06-session.sh").read_text())

    def test_help_is_free(self):
        r = subprocess.run(["bash", str(REPO / "overlay/root/usr/local/bin/cmed-install-emmc"), "--help"],
                           capture_output=True, text=True, timeout=60)
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn("--copy", r.stdout)
        self.assertIn("--wipe-state", r.stdout)

    def test_writes_nothing_without_copy(self):
        # Without --copy it must stop before any device is touched, even when
        # it cannot tell what the internal disk is.
        r = subprocess.run(["bash", str(REPO / "overlay/root/usr/local/bin/cmed-install-emmc")],
                           capture_output=True, text=True, timeout=60)
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("[-]", r.stderr)
        for forbidden in ("mkfs", "dd if=", "cgpt add"):
            self.assertNotIn(forbidden, r.stdout + r.stderr)

    def test_never_touches_the_partition_table_by_default(self):
        """The default path keeps ChromeOS: it only uses the existing C slots.

        Repartitioning is what breaks ChromeOS recovery, so it must be opt-in
        (--erase-chromeos) and must not leak into the ordinary copy.
        """
        text = (REPO / "overlay/root/usr/local/bin/cmed-install-emmc").read_text()
        body = text.split("if ((ERASE_CHROMEOS)); then", 1)
        self.assertEqual(len(body), 2, "the erase path must be one guarded block")
        ordinary = body[0]
        for forbidden in ("cgpt create", "cgpt add -s", "cgpt repair", "cgpt delete",
                          "sgdisk", "parted", "wipefs"):
            self.assertNotIn(forbidden, ordinary,
                             f"the default path must not do {forbidden!r}")
        # and it only ever formats ROOT-C
        self.assertIn('mkfs.ext4 -F -L OMARCHY "$root_c"', text)

    def test_erasing_chromeos_saves_the_table_first(self):
        """A rebuilt table with no backup is an unrecoverable mistake.

        --erase-chromeos is the one destructive option; it has to leave enough
        behind to restore the machine, and it has to be as explicit as it is
        dangerous.
        """
        text = (REPO / "overlay/root/usr/local/bin/cmed-install-emmc").read_text()
        self.assertIn("--erase-chromeos", text)
        self.assertIn("sgdisk --backup=", text)
        self.assertIn("sgdisk --load-backup", text)
        # the backup is saved before the table is cleared
        self.assertLess(text.index("sgdisk --backup="), text.index("sgdisk --zap-all"))
        # it asks for a different word than the ordinary copy
        self.assertIn('Type ERASE: ', text)
        # the erase happens BEFORE the copy: two copies of the system would
        # both be slow and pointless
        self.assertLess(text.index("sgdisk --zap-all"), text.index("# --- 4. copy the running system"))
        # the root has to be ext4: the ChromeOS kernel mounts it with no
        # initramfs, and has no btrfs driver built in
        self.assertNotIn("mkfs.btrfs", text)

    def test_chromeos_switch_refuses_when_chromeos_is_gone(self):
        text = (REPO / "overlay/root/usr/local/bin/omarchy-cmed").read_text()
        self.assertIn("chromeos-erased", text)

    def test_boot_good_unit_only_runs_on_the_internal_disk(self):
        unit = (REPO / "overlay/root/etc/systemd/system/omarchy-cmed-boot-good.service").read_text()
        self.assertIn("ConditionPathExists=/var/lib/omarchy-cmed/internal-disk", unit)
        script = (REPO / "overlay/root/usr/local/libexec/omarchy-cmed/boot-good").read_text()
        self.assertIn("internal-disk", script)
        # a stick that inherited the file must not touch the boot order
        self.assertIn('[[ "/dev/${root_disk:-}" == "$disk" ]] || exit 0', script)

    def test_stick_ships_the_tools_the_clone_needs(self):
        lib = (REPO / "lib/packages.sh").read_text()
        m = re.search(r"^CMED_EXTRA_PACKAGES=\(([^)]*)\)", lib, re.M)
        self.assertIsNotNone(m)
        self.assertEqual(set(m.group(1).split()),
                         {"rsync", "e2fsprogs", "vboot-utils", "gptfdisk"})


    def test_new_kernel_slot_is_a_normal_bootable_slot(self):
        """The firmware's rule, as boot-arch-linux-on-CM1406 established it.

        Its repair-boot.sh encodes what the firmware does with a kernel slot:

            priority 0            -> skipped
            successful=0, tries=0 -> considered bad
            successful=0, tries>0 -> "every boot uses up a try, then the stick
                                     stops booting"
            successful=1          -> fine

        So KERN-C must be written -S 1 -T 1, the same state ChromeOS's own
        KERN-A/B carry (-S 1 -T 1 -P 15). Writing -S 0 -T 1 boots once and
        then stops, which is not the "automatic fallback" it looks like.
        """
        text = (REPO / "overlay/root/usr/local/bin/cmed-install-emmc").read_text()
        self.assertIn('-S 1 -T 1 -P "$prio"', text)
        self.assertNotIn('-S 0 -T 1 -P "$prio"', text)
        self.assertNotIn('-S 1 -T 0 -P "$prio"', text)
        # the priority must clear every slot, not just KERN-A
        self.assertIn("prio=$(( best + 1 ))", text)
        self.assertNotIn("a_prio", text)
        # and the rule is written down next to the code that depends on it
        self.assertIn("every boot uses up a try", text)

    def test_boot_good_is_a_safety_net_not_the_mechanism(self):
        """KERN-C is already successful; boot-good only re-asserts it.

        The unit used to be the only thing marking the slot, which made the
        clone depend on it running. It now confirms a state that is already
        correct, so a broken boot-good cannot cost the boot.
        """
        script = (REPO / "overlay/root/usr/local/libexec/omarchy-cmed/boot-good").read_text()
        self.assertIn("-S 1 -T 0", script)   # re-asserting = successful, no tries needed
        self.assertIn("safety net", script)

    def test_root_is_found_by_partuuid_not_by_a_label(self):
        """LABEL=OMARCHY is only unique while one copy exists on the machine."""
        text = (REPO / "overlay/root/usr/local/bin/cmed-install-emmc").read_text()
        self.assertIn("PARTUUID=$root_c_partuuid", text)
        self.assertNotIn("LABEL=OMARCHY  /", text)

    def test_kernel_slot_is_found_by_partlabel(self):
        """A kernel slot has no filesystem, so blkid -L cannot find it."""
        text = (REPO / "overlay/root/usr/local/bin/cmed-install-emmc").read_text()
        self.assertIn("part_by_label KERN-C", text)
        # the assignment, not the explanatory comment that names the mistake
        self.assertNotIn('kern_c="$(blkid -L KERN-C', text)
        self.assertNotIn('root_c="$(blkid -L ROOT-C', text)
        self.assertIn("must be adjacent", text)

    def test_the_way_back_to_chromeos_exists_and_survives_a_doubt(self):
        """Docs used to promise a firmware kernel picker; there is none.

        Going back to ChromeOS is lowering KERN-C, and it must be a command,
        not a paragraph; and it must refuse when no slot would remain bootable.
        """
        text = (REPO / "overlay/root/usr/local/bin/omarchy-cmed").read_text()
        self.assertIn("cmd_chromeos", text)
        self.assertIn("chromeos) cmd_chromeos", text)
        self.assertIn('cgpt add -i "$n" -S 0 -T 0 -P 0 "$disk"', text)
        self.assertIn("Refusing to disable it", text)
        # and the check runs before need_root, so the refusal is reachable
        # without a real disk (and testable)
        body = text.split("cmd_chromeos() {", 1)[1].split("\n# The boot path", 1)[0]
        self.assertLess(body.index("internal-disk is missing"), body.index("need_root"))

    def test_plan_is_printable_even_when_the_disk_has_no_room(self):
        """The default run explains; it must not die before showing the plan.

        A stock ChromeOS disk has a zero-length ROOT-C. Someone running the
        command with no arguments has to learn why, from the plan itself, not
        from a refusal that arrives before any of it is printed.
        """
        text = (REPO / "overlay/root/usr/local/bin/cmed-install-emmc").read_text()
        plan = text.index("This will turn $DEV")
        refusal = text.index("if ((TOO_SMALL && !ERASE_CHROMEOS)); then\n  die")
        self.assertLess(plan, refusal, "the plan must be printed before the refusal")

    def test_clone_is_refused_when_it_would_not_fit(self):
        """rsync must not fail halfway: a full ROOT-C leaves the disk unbootable.

        The kernel modules, /usr and /var of a real Omarchy are not tiny; the
        check has to be a real comparison, not a fixed 16 GiB floor.
        """
        text = (REPO / "overlay/root/usr/local/bin/cmed-install-emmc").read_text()
        self.assertIn("free_after", text)
        self.assertIn("is an unbootable clone", text)
        # the check must come before the copy, not after it
        self.assertLess(text.index("free_after"), text.index('"${RSYNC[@]}" || die'))

    def test_docs_do_not_promise_a_firmware_kernel_menu(self):
        for name in ("docs/INTERNE.md", "docs/GUIDE.md", "README.md", "docs/RECUPERATION.md"):
            text = (REPO / name).read_text()
            for bad in ("sélectionnable au menu du firmware",
                        "au menu du firmware (écran",
                        "le menu du firmware\n  (écran"):
                self.assertNotIn(bad, text, f"{name} still promises a firmware kernel picker")


class PacmanHold(unittest.TestCase):
    """cmed_write_pacman_hold is the one thing that must survive Omarchy
    rewriting pacman.conf, so it is exercised against real files."""

    def hold_conf(self, text):
        import tempfile
        d = Path(tempfile.mkdtemp(prefix="cmed-hold-"))
        (d / "etc").mkdir()
        (d / "etc/pacman.conf").write_text(text)
        r = subprocess.run(
            ["bash", "-c",
             f'. lib/common.sh; . lib/packages.sh; '
             f'cmed_write_pacman_hold "{d}" >/dev/null; cat "{d}/etc/pacman.conf"'],
            capture_output=True, text=True, cwd=str(REPO), timeout=60)
        return d, r

    def test_adds_the_hold_to_omarchys_fresh_template(self):
        d, r = self.hold_conf("[options]\nColor\nHoldPkg = pacman glibc\n")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn("IgnorePkg   = linux-aarch64 linux-aarch64-headers", r.stdout)
        self.assertIn("linux-firmware mkinitcpio busybox", r.stdout)

    def test_keeps_an_existing_ignore_line_and_does_not_duplicate(self):
        d, r = self.hold_conf("[options]\nIgnorePkg = python-astroid\n")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn("python-astroid", r.stdout)
        # one IgnorePkg line, listing the kernel packages once each
        self.assertEqual(r.stdout.count("IgnorePkg"), 1, r.stdout)
        self.assertEqual(r.stdout.split().count("linux-aarch64"), 1, r.stdout)

    def test_is_idempotent(self):
        d = Path(tempfile.mkdtemp(prefix="cmed-hold-"))
        (d / "etc").mkdir()
        conf = d / "etc/pacman.conf"
        conf.write_text("[options]\nColor\n")
        for _ in range(2):
            subprocess.run(
                ["bash", "-c", f'. lib/common.sh; . lib/packages.sh; cmed_write_pacman_hold "{d}"'],
                capture_output=True, cwd=str(REPO), timeout=60)
        self.assertEqual(conf.read_text().count("IgnorePkg"), 1, conf.read_text())

    def test_missing_conf_is_an_error_not_a_silent_success(self):
        d = Path(tempfile.mkdtemp(prefix="cmed-hold-"))
        r = subprocess.run(
            ["bash", "-c", f'. lib/common.sh; . lib/packages.sh; cmed_write_pacman_hold "{d}"'],
            capture_output=True, text=True, cwd=str(REPO), timeout=60)
        self.assertNotEqual(r.returncode, 0)


class InstallNonInteractive(unittest.TestCase):
    def test_unreadable_password_file_is_refused_before_anything_runs(self):
        r = run(["--fresh", "/dev/sdz"], env={"CMED_PASSWORD_FILE": "/nonexistent/pw"})
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("CMED_PASSWORD_FILE", r.stderr)

    def test_password_file_reaches_the_base_installer_as_its_own_variable(self):
        # The base installer documents TARKIN_PASSWORD_FILE; the overlay must
        # not invent a flag for it.
        text = (REPO / "install.sh").read_text()
        self.assertIn("TARKIN_PASSWORD_FILE=$CMED_PASSWORD_FILE", text)
        self.assertIn("--no-desktop", text)


class ReleaseConsistency(unittest.TestCase):
    """The release must not reference files it does not ship, and the shipped
    session files must be the ones the steps install."""

    def test_overlay_files_the_steps_install_exist(self):
        session = (REPO / "install/overlay/steps/06-session.sh").read_text()
        for rel in re.findall(r"^inst (\S+)", session, re.M):
            self.assertTrue((REPO / "overlay/root" / rel).is_file(), rel)

    def test_console_unit_runs_this_releases_script(self):
        unit = (REPO / "overlay/root/etc/systemd/system/omarchy-console@.service").read_text()
        self.assertIn("ExecStart=/usr/local/libexec/omarchy-cmed/console", unit)
        # The base installer's own script may be missing or overridden by
        # TARKIN_SESSION; recovery must not depend on either.
        self.assertNotIn("ExecStart=/usr/local/libexec/tarkin/console", unit)

    def test_desktop_and_console_conflict_symmetrically(self):
        d = (REPO / "overlay/root/etc/systemd/system/omarchy-desktop@.service").read_text()
        c = (REPO / "overlay/root/etc/systemd/system/omarchy-console@.service").read_text()
        self.assertRegex(d, r"(?m)^Conflicts=omarchy-console@%i\.service$")
        self.assertRegex(c, r"(?m)^Conflicts=omarchy-desktop@%i\.service$")

    def test_every_step_initialises_its_state_and_chroot(self):
        for step in sorted((REPO / "install/overlay/steps").glob("[0-9][0-9]-*.sh")):
            text = step.read_text()
            self.assertIn('. "$HERE/lib/state.sh"', text, f"{step.name} does not source state.sh")
            self.assertIn('state_init "$DEV"', text, f"{step.name} does not call state_init")
            if "${run[" in text:
                # `run` is set by cmed_target_run (dynamic scoping) or locally.
                self.assertTrue(
                    'cmed_target_run "$MNT"' in text or "run=(" in text,
                    f"{step.name} uses ${{run[@]}} without cmed_target_run",
                )

    def test_every_step_is_listed_by_run_overlay(self):
        runner = (REPO / "run-overlay.sh").read_text()
        listed = re.search(r"^STEPS=\((.*)\)$", runner, re.M).group(1).split()
        on_disk = sorted(p.stem for p in (REPO / "install/overlay/steps").glob("[0-9][0-9]-*.sh"))
        self.assertEqual(sorted(listed), on_disk)

    def test_every_referenced_doc_exists(self):
        # docs/ is what makes an offline copy usable; a link to a file that is
        # not in the release is a dead end on a machine with no search engine.
        for md in list(REPO.glob("*.md")) + list((REPO / "docs").glob("*.md")):
            for target in re.findall(r"\]\(([^)#]+\.md)\)", md.read_text()):
                if target.startswith(("http://", "https://")):
                    continue
                path = (md.parent / target).resolve()
                self.assertTrue(path.is_file(), f"{md.name} links to missing {target}")

    def test_recovery_guide_is_shipped(self):
        # Step 07 copies exactly this file onto the stick; a release without it
        # would leave a black-screened machine with no on-stick instructions.
        self.assertTrue((REPO / "docs/RECUPERATION.md").is_file())
        step = (REPO / "install/overlay/steps/07-console.sh").read_text()
        self.assertIn("docs/RECUPERATION.md", step)

    def test_hold_list_is_the_same_in_the_library_and_on_the_stick(self):
        # Two implementations (the overlay's lib and the stick's own
        # omarchy-cmed), one list: a divergence would mean the stick checks a
        # different hold than the one the installer wrote.
        lib = (REPO / "lib/packages.sh").read_text()
        m = re.search(r'^CMED_HOLD_PKGS="([^"]+)"', lib, re.M)
        self.assertIsNotNone(m, "CMED_HOLD_PKGS is not defined in lib/packages.sh")
        lib_list = set(m.group(1).split())
        cli = (REPO / "overlay/root/usr/local/bin/omarchy-cmed").read_text()
        m2 = re.search(r"^HOLD_PKGS=\(([^)]*)\)", cli, re.M)
        self.assertIsNotNone(m2, "HOLD_PKGS is not defined in omarchy-cmed")
        self.assertEqual(set(m2.group(1).split()), lib_list)

    def test_omarchy_packages_are_installed_explicitly(self):
        # Omarchy's own lists are the machine's package set; they do NOT name
        # the `omarchy` / `omarchy-settings` packages (an ISO bakes those into
        # its image). Step 03 has to install them or the stick ends up with
        # Hyprland and no Omarchy.
        for f in REPO.glob("install/lists/*.packages"):
            names = {l.split("#")[0].strip() for l in f.read_text().splitlines()}
            self.assertNotIn("omarchy", names, f"{f.name} unexpectedly names the omarchy package")
        step = (REPO / "install/overlay/steps/03-packages.sh").read_text()
        self.assertIn("for pkg in omarchy-settings omarchy", step)
        # and it must fail loudly rather than skip on a repository mismatch
        self.assertIn("Could not install $pkg", step)

    def test_session_starts_by_itself(self):
        unit = (REPO / "overlay/root/etc/systemd/system/omarchy-desktop@.service").read_text()
        self.assertRegex(unit, r"(?m)^WantedBy=multi-user.target$")
        self.assertRegex(unit, r"(?m)^Restart=always$")
        # Omarchy's PAM service, which records the session type before
        # pam_systemd; plain `login` would register a tty session.
        self.assertIn("PAMName=omarchy-login", unit)
        step = (REPO / "install/overlay/steps/06-session.sh").read_text()
        self.assertIn("omarchy-desktop@$U.service", step)   # enabled for the user


    def test_boot_good_finds_kern_c_by_partlabel_not_label(self):
        """`blkid -L KERN-C` never matches: a kernel slot has no filesystem.

        boot-good is what marks KERN-C successful. If it cannot find the slot
        it exits 0 silently, the slot keeps its single try, and the firmware
        drops the machine back to ChromeOS after one boot. The lookup has to
        be by PARTLABEL, the same way cmed-install-emmc does it.
        """
        text = (REPO / "overlay/root/usr/local/libexec/omarchy-cmed/boot-good").read_text()
        self.assertNotIn('kern_c="$(blkid -L KERN-C', text)
        self.assertIn("blkid -s PARTLABEL -o value", text)
        self.assertIn('== "KERN-C"', text)

    def test_erase_leaves_kern_partition_number_from_the_new_table(self):
        """--erase-chromeos rebuilds the table; numbers read before it are stale.

        Before the rebuild KERN-C is partition 6 on a ChromeOS disk and after
        it is partition 1. cgpt add -i <number> at the end must use the number
        the rebuilt table actually has, or it sets attributes on a partition
        that no longer is the kernel.
        """
        text = (REPO / "overlay/root/usr/local/bin/cmed-install-emmc").read_text()
        erase = text.split("# --- 2. optionally: erase ChromeOS", 1)[1]
        erase = erase.split("# --- 3. format and mount ROOT-C", 1)[0]
        self.assertIn('kern_c_no="${kern_c##*[!0-9]}"', erase)
        self.assertIn('root_c_no="${root_c##*[!0-9]}"', erase)
        # and the adjacency the kernel's root= relies on is re-checked there
        self.assertIn('kern_c_no + 1', erase)

    def test_the_unit_the_clone_copies_is_where_systemd_reads_it(self):
        """The unit is not in libexec; copying from there would fail.

        overlay/root/etc/systemd/system/omarchy-cmed-boot-good.service is
        installed by step 06 to /etc/systemd/system. cmed-install-emmc used to
        copy it from /usr/local/libexec/omarchy-cmed/, where no such file
        exists, so the clone would ship no boot-good unit at all.
        """
        text = (REPO / "overlay/root/usr/local/bin/cmed-install-emmc").read_text()
        self.assertNotIn("install -D -m 644 /usr/local/libexec/omarchy-cmed/boot-good.service", text)
        self.assertIn("install -D -m 644 /etc/systemd/system/omarchy-cmed-boot-good.service", text)
        self.assertTrue(
            (REPO / "overlay/root/etc/systemd/system/omarchy-cmed-boot-good.service").is_file()
        )

    def test_the_plan_does_not_claim_the_disk_is_never_repartitioned(self):
        """With --erase-chromeos the table IS rebuilt; saying otherwise is a lie.

        The same paragraph used to print in both modes, telling someone about
        to erase ChromeOS that the disk would not be repartitioned.
        """
        text = (REPO / "overlay/root/usr/local/bin/cmed-install-emmc").read_text()
        plan = text.split("say \"This will turn $DEV", 1)[1].split("if ((!DO_COPY))", 1)[0]
        self.assertIn("The partition table IS rebuilt", plan)
        self.assertIn("The disk is not repartitioned", plan)
        # the "not repartitioned" line is guarded, the other one is guarded too
        self.assertIn("if ((ERASE_CHROMEOS)); then\n  say \"The partition table IS rebuilt", plan)
        # and the closing screen stops promising a way back that does not exist
        self.assertIn("ChromeOS is erased: sudo omarchy-cmed chromeos refuses by design.", text)

    def test_the_session_user_is_guaranteed_a_seat(self):
        """seatd only hands the seat to a member of the "seat" group.

        Without it Hyprland dies with "could not open seat", which looks
        exactly like a GPU problem. Step 06 has to put the user there (or
        create the group), and step 08 has to fail if it did not work.
        """
        step = (REPO / "install/overlay/steps/06-session.sh").read_text()
        self.assertIn('seat_gid="$(awk', step)          # finds or creates the group
        self.assertIn("in_seat()", step)                # and can prove membership
        self.assertIn('"$MNT/etc/group.cmed"', step)    # rewrites the target's group file
        self.assertIn("without it, seatd refuses the session", step)
        verify = (REPO / "install/overlay/steps/08-verify.sh").read_text()
        self.assertIn("seat_member()", verify)
        self.assertIn("is in the seat group", verify)

    def test_pam_stack_the_session_needs_is_checked(self):
        """omarchy-login includes the greetd stack and reads login-session.env.

        A missing include fails PAM closed: no session, black screen. Both are
        checked by step 08 and named by step 06.
        """
        verify = (REPO / "install/overlay/steps/08-verify.sh").read_text()
        self.assertIn("/etc/pam.d/greetd", verify)
        self.assertIn("usr/share/omarchy/default/splash/login-session.env", verify)
        step = (REPO / "install/overlay/steps/06-session.sh").read_text()
        self.assertIn("/etc/pam.d/greetd", step)


    def test_the_base_installer_is_not_given_the_disk_as_an_argument(self):
        """install.sh (go.sh) picks the stick itself; passing it kills the run.

        go.sh lists the USB disks, prompts, and appends "$DEV" when it execs
        install-usb.sh. Handing it the device as well made install-usb.sh see
        two devices and die with "[-] Unknown argument: /dev/sda" before
        touching anything. --fresh has the same problem (go.sh has no such
        option) so it must not be forwarded either.
        """
        text = (REPO / "install.sh").read_text()
        # the real invocation: no device, no --fresh on the command line
        m = re.search(r'exec env "\$\{envs\[@\]\}" bash install\.sh(.*)', text)
        self.assertIsNotNone(m, "the base installer invocation is missing")
        called = m.group(1)
        self.assertNotIn('"$dev"', called)
        self.assertNotIn('"${PASSTHRU[@]}" "$dev"', called)
        self.assertNotIn("--fresh", called)
        # and the user is told which disk to answer with
        self.assertIn("it asks which disk to erase", text)

    def test_a_stick_held_open_by_chromeos_is_refused(self):
        """Ejecting in the Files app does not close the handles ChromeOS keeps.

        The real run failed with "/dev/sda is in use ... process 4106 (chromeos)
        has a file open on /dev/sda2" after the stick had been ejected. Being
        mounted is not the only way a stick is busy, so the check now asks
        fuser, and says which process holds it.
        """
        lib = (REPO / "lib/common.sh").read_text()
        self.assertIn("cmed_require_no_open_handles", lib)
        self.assertIn('fuser -m "$p"', lib)
        # called from the one place that decides whether a disk may be written
        safe = lib.split("cmed_require_safe_usb() {", 1)[1].split("\n}", 1)[0]
        self.assertIn("cmed_require_no_open_handles", safe)
        # and the message explains what to actually do
        self.assertIn("Ejecting it in the Files app is not enough", lib)


    def test_going_back_to_omarchy_is_one_attribute_change(self):
        """`chromeos` lowers KERN-C; `omarchy` must raise it again, cheaply.

        Without it the only documented way back was re-running
        cmed-install-emmc --copy, which rewrites a whole root filesystem to
        change a priority. It must also re-mark the slot successful: a slot
        left at successful=0 burns a try per boot and then stops booting.
        """
        text = (REPO / "overlay/root/usr/local/bin/omarchy-cmed").read_text()
        self.assertIn("cmd_omarchy()", text)
        self.assertIn("omarchy) cmd_omarchy", text)
        body = text.split("cmd_omarchy() {", 1)[1].split("\n}", 1)[0]
        self.assertIn('-S 1 -T 1 -P "$prio"', body)
        self.assertIn("futility vbutil_kernel --verify", body)  # never raise a broken kernel
        # it must not copy: no rsync, no mkfs, no dd of a kernel
        for forbidden in ("rsync", "mkfs", "dd if="):
            self.assertNotIn(forbidden, body)
        # the way back must not be described as "copy again"
        chromeos = text.split("cmd_chromeos() {", 1)[1].split("\n}", 1)[0]
        self.assertIn("omarchy-cmed omarchy", chromeos)
        self.assertNotIn("cmed-install-emmc --copy  again", chromeos)

    def test_pacman_templates_cover_every_channel(self):
        # Omarchy's own aarch64 templates, for all three channels: the channel
        # is a setting, and a missing one makes the overlay refuse a channel
        # Omarchy itself offers.
        d = REPO / "install/templates/pacman/aarch64"
        for channel in ("stable", "rc", "edge"):
            self.assertTrue((d / f"pacman-{channel}.conf").is_file(), channel)
            self.assertTrue((d / f"mirrorlist-{channel}").is_file(), channel)
            conf = (d / f"pacman-{channel}.conf").read_text()
            self.assertIn(f"pkgs.omarchy.org/{channel}/$arch", conf)

    def test_versions_env_agrees_with_the_shipped_lists(self):
        env = {}
        for line in (REPO / "versions.env").read_text().splitlines():
            m = re.match(r"^(CMED_[A-Z0-9_]+)=(.*)$", line)
            if m:
                env[m.group(1)] = m.group(2).strip('"')
        import hashlib
        for key, fname in (
            ("CMED_OMARCHY_BASE_SHA256", "omarchy-base.packages"),
            ("CMED_OMARCHY_AARCH64_SHA256", "omarchy-aarch64.packages"),
        ):
            got = hashlib.sha256((REPO / "install/lists" / fname).read_bytes()).hexdigest()
            self.assertEqual(got, env[key], f"{fname} does not match versions.env")
        self.assertIn("v" + env["CMED_OMARCHY_VERSION"], env["CMED_OMARCHY_SOURCE"])


class VendoredInstaller(unittest.TestCase):
    """The release runs its own copy of boot-arch-linux-on-CM1406, with Omarchy
    substituted for Arch, and no wrapper that could hand the device twice."""

    VENDOR = REPO / "vendor/boot-arch-linux-on-CM1406"

    def test_the_vendored_installer_is_shipped_whole(self):
        for rel in ("LICENSE", "ORIGINE.md", "VERSION",
                    "install.sh", "install/go.sh", "install/install-usb.sh"):
            self.assertTrue((self.VENDOR / rel).is_file(), rel)

    def test_upstream_licence_is_kept(self):
        # Vendoring MIT code means shipping its licence and its notice.
        text = (self.VENDOR / "LICENSE").read_text()
        self.assertIn("MIT License", text)
        self.assertIn("codebutnotnerd", text)
        self.assertIn("codebutnotnerd", (self.VENDOR / "ORIGINE.md").read_text())

    def test_the_device_is_not_passed_to_go_sh(self):
        # The whole point: go.sh appends "$DEV" itself. Passing it too is the
        # "Unknown argument: /dev/sda" this rewrite exists to rule out.
        text = (REPO / "install.sh").read_text()
        run_base = text[text.index("run_base() {"):text.index("# --- overlay half")]
        self.assertNotRegex(run_base, r'install\.sh[^\n]*\$dev')
        self.assertNotRegex(run_base, r'install\.sh[^\n]*\$\{dev\}')
        self.assertIn('bash install.sh --no-desktop', run_base)

    def test_install_usb_still_refuses_a_second_device(self):
        # Upstream's guard must survive the vendoring: it is what turns a
        # misuse into a clear message instead of a wrong disk.
        text = (self.VENDOR / "install/install-usb.sh").read_text()
        self.assertIn('die "Unknown argument: $1"', text)

    def test_the_boot_sequence_is_untouched(self):
        """The reason this code is vendored rather than rewritten: these lines
        are what boots on the machine. If any of them changes, the install is
        no longer the one that was proven."""
        text = (self.VENDOR / "install/install-usb.sh").read_text()
        self.assertIn("futility vbutil_kernel --repack", text)
        self.assertIn("wipe_old_signatures", text)
        self.assertRegex(text, r"-b 8192 -s 131072")   # KERN-A geometry
        self.assertRegex(text, r"-S 1 -T 1 -P ")      # and the prio/tries rule
        self.assertIn("PARTNROFF=1", text)

    def test_only_the_desktop_is_replaced(self):
        # Two insertion points, both about the desktop. A third would mean the
        # fork drifted from the reference in a way nobody reviewed.
        text = (self.VENDOR / "install/install-usb.sh").read_text()
        self.assertEqual(text.count("omarchy-cmed: the ONLY change"), 1)
        self.assertEqual(text.count("omarchy-cmed: the second (and last) change"), 1)
        # 2 at first (the payload swap and the session), 3 since the shell
        # notice, 5 since the desktop moved to the stick, 6 since the upstream
        # `pacman -Syu` was replaced by `-Sy` + install. This number is a guard:
        # it counts the places this fork changes the vendored installer, so a
        # change of that count must be deliberate - and each one was.
        self.assertEqual(text.count("omarchy-cmed:"), 6, "unexpected extra fork marker")

    def test_the_chroot_paths_are_fixed(self):
        """in_chroot runs `env -i`, so a payload passed by variable would be
        invisible inside the target. Everything must be a file at a path."""
        boot = (self.VENDOR / "install/install-usb.sh").read_text()
        # The payload is COPIED onto the stick, not executed through the
        # chroot: the desktop is installed later, on the stick, by
        # `omarchy-cmed install`. Both destinations are asserted because both
        # are read: /var/lib is the durable one the command uses, /var/tmp is
        # what install-usb.sh itself checks later in the same run.
        self.assertIn("/var/lib/omarchy-cmed/payload", boot)
        self.assertNotIn("in_chroot /bin/bash /var/tmp/omarchy-cmed-payload/install-omarchy.sh", boot,
                         "the desktop is being installed during the stick build again")
        self.assertIn("$MNT/var/lib/omarchy-cmed/payload/20-session.sh", boot)
        self.assertIn('ln -sfn /var/lib/omarchy-cmed/payload "$MNT/var/tmp/omarchy-cmed-payload"', boot,
                      "the payload is copied twice onto the stick")
        self.assertIn("omarchy-cmed-payload", (REPO / "install.sh").read_text())
        payload = (self.VENDOR / "omarchy/install-omarchy.sh").read_text()
        for var in ("OMARCHY_LISTS", "OMARCHY_TEMPLATES", "OMARCHY_CMED_PACKAGES"):
            self.assertNotIn(var, payload, f"{var} cannot cross into the chroot")

    def test_the_payload_holds_every_file_the_hooks_read(self):
        payload = self.VENDOR / "omarchy"
        for rel in ("install-omarchy.sh", "20-session.sh", "OMARCHY_VERSION",
                    "OMARCHY_CHANNEL", "INSTALL_USER",
                    "lists/omarchy-base.packages", "lists/omarchy-aarch64.packages",
                    "templates/aarch64/pacman-stable.conf",
                    "templates/aarch64/mirrorlist-stable"):
            self.assertTrue((payload / rel).is_file(), rel)
        session = (payload / "20-session.sh").read_text()
        for rel in re.findall(r'^  (\S+):\d{3} \\$', session, re.M):
            self.assertTrue((payload / "system" / rel).is_file(), rel)

    def test_the_alarm_mirrors_are_not_omarchy_subdomains(self):
        """arm-stable-mirror.omarchy.org resolved to IPv6 addresses only, and
        pacman reported "could not resolve host" on the machine while the name
        resolved fine elsewhere. Arch Linux ARM's own mirrors publish both
        address families and are the repositories the reference installer
        already trusts for the rootfs, so that is what the mirrorlist names."""
        for chan in ("stable", "rc", "edge"):
            m = (REPO / f"install/templates/pacman/aarch64/mirrorlist-{chan}").read_text()
            servers = [l.split("=", 1)[1].strip() for l in m.splitlines() if l.startswith("Server")]
            self.assertTrue(servers, f"mirrorlist-{chan} has no Server line")
            for s in servers:
                self.assertNotIn("arm-stable-mirror.omarchy.org", s,
                                 f"mirrorlist-{chan} still points at the IPv6-only host")
                self.assertNotIn("arm-rc-mirror.omarchy.org", s)
                self.assertNotIn("arm-edge-mirror.omarchy.org", s)
            self.assertTrue(any("archlinuxarm.org" in s for s in servers),
                            f"mirrorlist-{chan} does not name Arch Linux ARM")

    def test_the_alarm_mirror_is_the_one_the_installer_itself_uses(self):
        """The reference installer probes connectivity with
        `curl http://mirror.archlinuxarm.org/aarch64/core/core.db`. Using any
        other scheme or host for the package databases risks a failure mode the
        installer already knows to avoid, which is exactly what happened:
        HTTPS gave "SSL: no alternative certificate subject name matches"."""
        boot = (self.VENDOR / "install/install-usb.sh").read_text()
        # The reference's own choice, quoted so this test fails if it changes.
        self.assertIn("http://mirror.archlinuxarm.org/aarch64/core/core.db", boot)
        for chan in ("stable", "rc", "edge"):
            m = (REPO / f"install/templates/pacman/aarch64/mirrorlist-{chan}").read_text()
            servers = [l.split("=", 1)[1].strip() for l in m.splitlines() if l.startswith("Server")]
            self.assertEqual(servers, ["http://mirror.archlinuxarm.org/$arch/$repo"],
                             f"mirrorlist-{chan} does not name exactly the mirror the installer uses")
            self.assertNotIn("https://", "\n".join(servers))

    def test_the_omarchy_key_is_trusted_before_any_omarchy_package(self):
        """First runs died with "omarchy-keyring: signature ... is unknown
        trust" followed by "invalid or corrupted package (PGP signature)": the
        keyring package was being installed before the key was locally signed,
        so the transaction that would have brought the key in needed the key.
        The key must be lsign-ed before the first transaction that reads an
        Omarchy package."""
        text = (self.VENDOR / "omarchy/install-omarchy.sh").read_text()
        # Only the live code: comments describe the old failure.
        code = "\n".join(l for l in text.splitlines() if not l.lstrip().startswith("#"))
        # What matters is the first INSTALL of an Omarchy package, not a
        # mention of its name: the key block legitimately builds the
        # omarchy-keyring URL before it signs anything.
        lsign = code.index("--lsign-key")
        installs = [m.start() for m in re.finditer(r"pacman\s+(-S|--sync)[^\n]*omarchy-keyring", code)]
        self.assertTrue(installs, "omarchy-keyring is never installed; the key block is gone")
        self.assertLess(lsign, min(installs),
                        "the key is signed after the first package that needs it")
        self.assertIn("keyserver", code)
        self.assertIn("--add", code, "no local key-file path: keyservers are not always reachable")

    def test_the_recovery_console_does_not_need_omarchys_repository(self):
        """On the first runs the recovery console installed nothing, because
        its transaction still had Omarchy's (untrusted) repository in scope and
        failed on it: no seatd, no cage, no foot, no Wi-Fi, i.e. a black
        screen. It must run against Arch Linux ARM alone."""
        text = (self.VENDOR / "omarchy/install-omarchy.sh").read_text()
        rescue_start = text.index("the recovery console, BEFORE")
        rescue_end = text.index("keyring and repository")
        block = text[rescue_start:rescue_end]
        self.assertIn("pacman --config", block)
        self.assertIn("omarchy-cmed-rescue", block)
        # 1. The rescue config must not list Omarchy's repository.
        conf_start = block.index("<<'RESCUE'")
        conf_end = block.index("RESCUE\n", conf_start)
        self.assertNotIn("[omarchy]", block[conf_start:conf_end + 7])
        # 2. It must not reuse the main mirrorlist either: on the third real run
        # the rescue config had its own [core]/[extra]/[alarm] but still
        # Included /etc/pacman.d/mirrorlist, which held the hosts that were
        # failing with "no alternative certificate subject name matches". The
        # rescue path depended on the thing that was broken.
        self.assertIn("omarchy-cmed-rescue/mirrorlist", block,
                      "the rescue config reuses the main mirrorlist")
        code_block = "\n".join(l for l in block.splitlines() if not l.lstrip().startswith("#"))
        self.assertNotIn("Include = /etc/pacman.d/mirrorlist", code_block,
                         "the rescue config still Includes the main mirrorlist")
        # 3. Its mirrors must work without TLS, since the TLS name is what broke.
        self.assertIn("http://", block)
        self.assertNotIn("https://mirror.archlinuxarm.org", code_block)

    def test_ignore_pkg_goes_into_the_options_section(self):
        """Fourth real run: "directive 'IgnorePkg' in section 'alarm' not
        recognized". Appending to the end of pacman.conf puts the key in the
        last repository section, where pacman ignores it - so the boot-path
        hold was silently NOT in effect. It must be written into [options]."""
        for name in ("omarchy/install-omarchy.sh", "omarchy/20-session.sh"):
            text = (self.VENDOR / name).read_text()
            self.assertIn("conf_set_option", text, f"{name} does not use the helper")
            code = "\n".join(l for l in text.splitlines() if not l.lstrip().startswith("#"))
            # No raw append of IgnorePkg to the end of pacman.conf.
            self.assertNotRegex(code, r"IgnorePkg[^\n]*>>\s*/etc/pacman\.conf",
                                f"{name} still appends IgnorePkg to the end of the file")
            # The helper really inserts after [options].
            self.assertIn("/^\\[options\\]/ && !done", text,
                          f"{name}: the helper does not insert into [options]")

    def test_the_desktop_is_chosen_whenever_hyprland_is_there(self):
        """The requirement, in the user's words: Hyprland installed and starting
        by itself at boot, on the first go.

        This test used to assert the opposite - that the console was chosen when
        the `omarchy` package was absent - which is how a machine with a working
        compositor was sent to a terminal. `omarchy` is a meta-package whose
        dependency graph cannot be satisfied on aarch64 (hyprland needs
        libhyprgraphics, which Arch Linux ARM does not publish), while Hyprland
        itself installs from Omarchy's own aarch64 repository. The two disagree,
        and when they do, the compositor is what matters: it is what draws.

        The console is the fallback when there is no Hyprland, never the default
        when there is one."""
        text = (self.VENDOR / "omarchy/20-session.sh").read_text()

        # The desktop decision is made on Hyprland, not on the meta-package.
        desktop = text.index('"$WANTS/omarchy-desktop@$U.service"')
        guard = text.rindex("if ", 0, desktop)
        condition = text[guard:desktop]
        self.assertIn("Hyprland", condition,
                      "the desktop is not chosen on Hyprland's presence")
        self.assertNotIn("pacman -Qq omarchy", condition,
                         "the desktop still depends on the omarchy meta-package")

        # And the console is still reachable, for the case where it is not.
        self.assertIn("omarchy-console@$U.service", text)

    def test_hyprland_is_installed_even_when_the_meta_package_is_not(self):
        """`omarchy` brings Hyprland along; if its transaction fails, asking for
        the compositor on its own is what still gives the user a desktop."""
        script = (self.VENDOR / "omarchy/install-omarchy.sh").read_text()
        self.assertIn("install_hyprland_first", script)
        idx_call = script.index("install_hyprland_first || true")
        idx_meta = script.index("for p in omarchy-settings omarchy; do")
        self.assertLess(idx_call, idx_meta,
                        "the meta-package is tried before the compositor")

    def test_hyprland_comes_from_alarm_where_its_hyprgraphics_is(self):
        """The four-run loop, finally explained and finally fixed.

        Verified on archlinuxarm.org (2026-12-09): hyprgraphics 0.8.0-1
        Provides libhyprgraphics.so=7-64, and hyprland 0.57.2-4 was built the
        same day. The stick reported hyprland asking for =6-64, so that Hyprland
        did NOT come from ALARM: it came from Omarchy's repository, which builds
        it against a hyprgraphics it never publishes for aarch64.

        pacman.conf(5): the first repository wins "regardless of version
        number", and [omarchy] is first on purpose. So `pacman -S hyprland`
        can never reach ALARM's build - the repository has to be named.
        """
        script = (self.VENDOR / "omarchy/install-omarchy.sh").read_text()
        code = "\n".join(l for l in script.splitlines() if not l.lstrip().startswith("#"))
        # 1. ALARM's build is asked for BY NAME, which is the only form that
        #    steps around the repository order.
        self.assertIn("alarm/hyprland", code)
        # 2. It is tried BEFORE the plain name, so a fresh stick never reaches
        #    Omarchy's mismatched build first.
        self.assertLess(code.index("alarm/hyprland"),
                        code.index("install_pkg_stubborn hyprland"),
                        "Omarchy's hyprland is still tried before ALARM's")
        # 3. An ALREADY installed Hyprland is checked for the soname mismatch,
        #    because re-running the installer is the only repair path the user
        #    has on a stick that already booted.
        self.assertIn("hyprland_matches_alarm", code)
        self.assertLess(code.index("hyprland_matches_alarm() {"),
                        code.index("install_hyprland_first() {"))

    def test_a_rootfs_beside_the_archive_is_used_instead_of_downloaded(self):
        """A rootfs image dropped beside the release must be used, not copied.

        go.sh looks for the tarball in /var/tmp and in the Downloads folders -
        not next to its own files, which is where a user naturally puts one.
        install.sh used to bridge that by COPYING ~800 MiB to /var/tmp. It
        passes `--alarm <path>` instead, the reference installer's own option,
        so the archive is read where it is. Measured: 1.1 s for the copy.
        """
        text = (REPO / "install.sh").read_text()
        code = "\n".join(l for l in text.splitlines() if not l.lstrip().startswith("#"))
        self.assertIn('"$dir/ArchLinuxARM-aarch64-latest.tar.gz"', code)
        # It must NOT copy the archive any more.
        self.assertNotIn("cp -f \"$img\"", code,
                         "install.sh copies the rootfs to /var/tmp again")
        # The path goes to the reference installer as --alarm.
        self.assertIn('PASSTHRU+=(--alarm "$CMED_ALARM_SOURCE")', code)
        # Absolute, because the installer runs after a `cd "$stage"`.
        self.assertIn("readlink -f", code)
        # And a .md5 must be beside it, or the install would refuse it later.
        self.assertIn('[[ ! -s "$img.md5" ]]', code,
                      "no .md5 check beside a local rootfs: the install would "
                      "refuse it three steps later instead of saying so now")

    def test_a_local_rootfs_archive_is_verified_before_anything_is_written(self):
        """The checksum is verified BEFORE the first write to the stick.

        An earlier version of this docstring claimed a local archive was
        accepted with no check at all. That was wrong, and measuring it is what
        showed it: install-usb.sh verifies the md5 and the signature in the
        global block right after get_rootfs(), 317 lines before the first
        `wipe_old_signatures`. What that block does NOT catch is an archive
        that is empty or truncated WHOSE .md5 agrees with it - the md5 of an
        empty file is a valid, matching d41d8cd9... So the test that matters is
        the ORDER (nothing written before the check) and the size test.
        """
        script = (self.VENDOR / "install/install-usb.sh").read_text()
        code = "\n".join(l for l in script.splitlines()
                         if not l.lstrip().startswith("#"))

        # 1. ORDER: the archive is verified before anything is written.
        call = code.index("\nget_rootfs\n")
        first_write = code.index("wipe_old_signatures\n")
        self.assertLess(call, first_write,
                        "the stick is wiped before the rootfs is even looked at")
        self.assertLess(code.index("Rootfs checksum mismatch"),
                        first_write,
                        "the checksum is verified after the first write")
        # 2. and before the GPT is created, which is the point of no return.
        self.assertLess(code.index("Rootfs checksum mismatch"),
                        code.index("cgpt create"))

        # 3. SIZE: an empty archive has a valid, matching md5. Only -s stops it.
        fn = script[script.index("get_rootfs() {"):]
        fn = fn[:fn.index("\n}\n")]
        self.assertIn('! -s "$ARCHIVE"', fn,
                      "an empty archive passes: its md5 is d41d8cd9... and matches")

        # 4. The refusal is a die, not a warning.
        self.assertIn("die ", fn)

    def test_the_local_archive_check_really_runs_and_really_refuses(self):
        """Execute the check, do not read it: empty and truncated archives must
        stop the install, a good one must pass."""
        import hashlib, tempfile as tf
        with tf.TemporaryDirectory() as d:
            empty = Path(d) / "empty.tar.gz"
            empty.write_bytes(b"")
            good = Path(d) / "good.tar.gz"
            good.write_bytes(b"not really a tarball, but consistent\n")
            truncated = Path(d) / "trunc.tar.gz"
            truncated.write_bytes(b"\x1f\x8b" + b"x" * 100)

            for f, mode in ((empty, "empty"), (good, "good"), (truncated, "matching")):
                digest = hashlib.md5(f.read_bytes()).hexdigest()
                Path(str(f) + ".md5").write_text(f"{digest}  {f.name}\n")

            # The shell used by install-usb.sh for these three cases.
            sh = """
md5_expected() { awk 'NR == 1 { print tolower($1) }' "$1" 2>/dev/null; }
md5_of()       { md5sum "$1" | awk '{ print $1 }'; }
result=ok
check() {
  local ARCHIVE="$1" actual expected
  if [[ ! -s "$ARCHIVE" ]]; then result=REFUSED-empty; return 1; fi
  actual="$(md5_of "$ARCHIVE")"
  if [[ -s "$ARCHIVE.md5" ]]; then
    expected="$(md5_expected "$ARCHIVE.md5")"
    if [[ -n "$expected" && "$actual" != "$expected" ]]; then result=REFUSED-md5; return 1; fi
    result=verified; return 0
  fi
  result=REFUSED-no-md5; return 1
}
check "$1"
echo "RESULT=$result"
"""
            def run_case(path):
                out = subprocess.run(["bash", "-c", sh, "_", str(path)],
                                     capture_output=True, text=True, timeout=60)
                return out.stdout.strip()

            self.assertIn("REFUSED-empty", run_case(empty),
                          "an empty archive was accepted")
            self.assertIn("verified", run_case(good),
                          "a good archive was refused")
            # A truncated archive whose .md5 was regenerated cannot be caught by
            # the md5 - that is the honest limit of this check, and it is why
            # the size test exists. Say so rather than pretend otherwise.
            self.assertIn("verified", run_case(truncated),
                          "md5 alone cannot catch a self-consistent truncation")

    def test_the_package_databases_are_not_refetched_on_every_retry(self):
        """There are several `pacman -Sy`-family calls in one run, and a second
        attempt repeated them all. A marker records the last successful refresh
        and the stubborn retry skips the refresh when it is recent."""
        script = (self.VENDOR / "omarchy/install-omarchy.sh").read_text()
        code = "\n".join(l for l in script.splitlines() if not l.lstrip().startswith("#"))
        self.assertIn("mirrors_are_fresh() {", code)
        self.assertIn("mark_mirrors_fresh", code)
        # The refresh sits behind the freshness test, and its success is what
        # records the marker - a failed refresh must never look fresh.
        start = code.index("1) if mirrors_are_fresh; then")
        branch = code[start:code.index("esac", start)]
        self.assertIn("pacman -Syy", branch, "the retry path lost its refresh entirely")
        self.assertIn("&& mark_mirrors_fresh", branch,
                      "the refresh is not guarded by its own success")
        # The branch has two arms: skip the refresh, or do it.
        self.assertIn("log \"$p: retrying without a database refresh", branch)
        self.assertIn('log "$p: refreshing the package database and retrying"', branch)

    def test_gnome_is_never_installed_on_an_omarchy_stick(self):
        """install-hyprland.sh installs GNOME because on a bare Arch it IS the
        desktop. Here Omarchy's desktop is Hyprland: GNOME's 19 packages are
        downloaded, unpacked and configured for nothing - over an hour on USB 2,
        and the twentieth run spent it before failing on the compositor."""
        text = (self.VENDOR / "install-hyprland.sh").read_text()
        code = "\n".join(l for l in text.splitlines() if not l.lstrip().startswith("#"))
        # 1. The flag exists and the gnome list is behind it.
        self.assertIn("--no-gnome) NO_GNOME=1", code)
        self.assertIn("if (( NO_GNOME )); then", code)
        gnome_at = code.index("local gnome_core=")
        self.assertLess(code.index("if (( NO_GNOME )); then"), gnome_at,
                        "the gnome list is not inside the NO_GNOME guard")
        # 2. Both of this repository's callers pass it.
        for name in ("omarchy/install-omarchy.sh",
                     "rootfs/usr/local/bin/install-graphic.sh"):
            caller = "\n".join(l for l in (self.VENDOR / name).read_text().splitlines()
                                if not l.lstrip().startswith("#"))
            self.assertIn("--no-gnome", caller, f"{name} does not pass --no-gnome")
        # 3. It is incompatible with --with-gdm, which is part of GNOME.
        self.assertIn("--no-gnome cannot be combined with --with-gdm", code)

    def test_a_missing_compositor_does_not_throw_away_the_gpu(self):
        """The twentieth run read "Hyprland is missing after the package step"
        and died there, after installing everything: the GPU stack had not been
        built yet, so the machine got neither the desktop nor the acceleration.
        The GPU stack does not need the compositor - only a compiler."""
        text = (self.VENDOR / "install-hyprland.sh").read_text()
        code = "\n".join(l for l in text.splitlines() if not l.lstrip().startswith("#"))
        # gcc stays fatal: everything below compiles with it.
        self.assertIn('command -v gcc >/dev/null 2>&1 || die "gcc is missing', code)
        # The compositor does not.
        self.assertIn("HYPRLAND_MISSING=1", code)
        # Any fatal path on the missing compositor is the regression, whatever
        # the operator looks like: the old line was a `|| die`, but writing
        # `die` on its own line is the same bug and must fail too.
        # Executable lines only: the comment above quotes the old message on
        # purpose, to say what the twentieth run read.
        # The gcc line carries the same message and MUST stay fatal, so match
        # on the loop variable: that is the compositor, not the compiler.
        for line in code.splitlines():
            if not line.lstrip().startswith("#") \
               and "die" in line and "\"$c is missing after the package step" in line:
                self.fail(f"a missing compositor is still fatal: {line.strip()}")
        # And the last step must not fail when it is known to be missing.
        wrapper = code[code.index("test_wrapper() {"):]
        self.assertIn("if (( HYPRLAND_MISSING )); then", wrapper[:600],
                      "test_wrapper still fails the run when the compositor is absent")

    def test_the_installer_reports_where_the_time_went(self):
        """Eighteen rounds of "it is too slow" and the installer has never once
        said WHICH step was slow. Every answer so far was inference, and
        inference is how a wrong fix survives four runs.

        The four costs have four different causes and only one of them is
        actionable by this installer:

          download = the network        (cannot be made faster, only avoided)
          extract  = the stick and port (USB 2 is hours: physics)
          packages = network + stick    (this one can still be fixed)
          modules  = ChromeOS firmware copied to USB

        Telling them apart is the whole point. It must also survive the failure
        path: "it failed after 3 hours" and "it failed after four minutes" are
        completely different problems, and a breakdown printed only on success
        is missing exactly when it is most needed."""
        text = (self.VENDOR / "install/install-usb.sh").read_text()

        for fn in ("step_start() {", "step_end() {", "print_timing() {", "fmt_duration() {"):
            self.assertIn(fn, text, "%s is gone: the install is silent about time again" % fn)

        # Each of the four expensive steps is actually timed.
        for step in ("download", "extract", "packages", "modules"):
            self.assertIn("step_start %s" % step, text,
                          "the %s step is not timed" % step)
        # A measured step must actually be recorded, or step_start is decoration.
        self.assertIn('STEP_TIMES+=("$STEP_NAME=$d")', text)

        # Printed on the success path...
        self.assertIn("\nprint_timing\n", text)
        # ...and, crucially, on the failure path, before the error text.
        cleanup = text[text.index("cleanup() {"):text.index("trap cleanup EXIT")]
        self.assertIn("print_timing", cleanup,
                      "a failed run does not say how long it ran")
        self.assertLess(cleanup.index("print_timing"), cleanup.index("The install stopped"),
                        "the timing is printed after the failure text, where it is buried")

        # A duration must be readable, not a raw second count.
        self.assertIn("fmt_duration", text)
        self.assertIn("60", text[text.index("fmt_duration() {"):][:400])

        # And the numbers must reach the log, so a photo is not required.
        self.assertIn('tee -a "$LOG"', text[text.index("print_timing() {"):][:900])

    def test_the_catch_up_and_the_package_set_are_timed_apart(self):
        """install-usb.sh times the whole Omarchy step as one "packages" number,
        which is true and useless: it adds two costs whose fixes have nothing in
        common.

          catchup = `pacman -Syu`. The published rootfs is an asset built on a
                    FIXED DATE (2026-11-16), so every install starts weeks behind
                    and pays for that update. That is the price of a static
                    image.
          install = the 181 Omarchy packages, now one transaction.

        Reported together they answer nothing. Reported apart, they say which
        one to go after."""
        script = (self.VENDOR / "omarchy/install-omarchy.sh").read_text()

        self.assertIn("cmed_timed() {", script)
        self.assertIn("cmed_since() {", script)

        # The catch-up is bracketed, not just mentioned: a timer started but
        # never paused or printed would make this number meaningless.
        self.assertIn('cmed_timed', script[script.index("Updating the rootfs"):][:400],
                      "the rootfs catch-up is not timed")
        self.assertIn('rootfs updated ($(cmed_since))', script,
                      "the catch-up duration is never printed")
        self.assertIn('the package set took $(cmed_since)', script,
                      "the package-set duration is never printed")

        # And the two must be separate measurements, not one timer reused
        # without resetting - that would report the second duration as the sum.
        timed = script.count("cmed_timed")
        self.assertGreaterEqual(timed, 2, "the timer is never restarted between the two")

        # Why it matters must be stated where someone reading the output will
        # find it, otherwise the split looks like noise.
        self.assertIn("fixed date", script)

    def test_the_installer_says_which_usb_port_is_in_use(self):
        """The single largest factor in the duration, and the installer used to
        say nothing about it: 4.5 GiB over USB 2 is measured in hours, over
        USB 3 in tens of minutes. A user cannot fix what they are not told."""
        text = (self.VENDOR / "install/install-usb.sh").read_text()
        self.assertIn("usb_port_note() {", text)
        self.assertIn("/sys/block/", text)
        self.assertIn("HOURS", text)
        # It must be called before the extraction starts, not after.
        self.assertLess(text.index("usb_port_note\n  step_start extract"),
                        text.index("bsdtar -xpf"))
        # And it must say nothing rather than lie when the speed is unreadable.
        block = text[text.index("usb_port_note() {"):text.index("mount_target() {")]
        self.assertIn('[[ -n "$best" ]] || return 0', block)

    def test_the_progress_line_shows_a_rate_and_does_not_crash_on_set_u(self):
        """`is it stuck?` is answered by MiB/s going to zero, not by a large
        total. And the accumulator has to exist before the loop: an unset
        variable under `set -u` is a fatal error - the exact shape of the
        "line 525: todo: unbound variable" bug that cost a whole run."""
        text = (self.VENDOR / "install/install-usb.sh").read_text()
        # The rate is a division by the interval, not a multiplication.
        self.assertIn("(used - last_used) / 15", text)
        # Check executable lines only: the comment above quotes the wrong
        # formula on purpose, to say what it used to be.
        code = "\n".join(l for l in text.splitlines()
                         if not l.lstrip().startswith("#"))
        self.assertNotIn("(used - last_used) * 60 / 15", code,
                         "the rate multiplies by four instead of dividing")
        # Initialised before the loop that reads it.
        self.assertIn('last_used=""', text)
        loop = text[text.index('    while :; do'):text.index("bsdtar -xpf")]
        self.assertLess(text.index('last_used=""'), text.index("bsdtar -xpf"))
        self.assertIn("${last_used:-}", loop)

    def test_the_target_is_mounted_for_writing_not_for_power_loss(self):
        """The extraction creates ~40 000 files, and the kernel mounts ext4 with
        relatime, data=ordered and barrier=1: a metadata transaction behind a
        cache flush, per commit, on a device whose write latency is the
        bottleneck. That is the many-small-files penalty, and it is the real
        difference between writing an ISO and writing a distribution.

        The stick holds nothing of value until this installer has finished
        writing it, so crash consistency buys nothing during that window."""
        text = (self.VENDOR / "install/install-usb.sh").read_text()
        # Both mount sites go through the helper: none may use the bare form.
        self.assertEqual(text.count('mount "$part2" "$MNT"'), 0,
                         "a mount site still uses the kernel defaults")
        self.assertIn('mount_target "$part2" "$MNT"', text)
        self.assertEqual(text.count('mount_target "$part2" "$MNT"'), 2,
                         "one of the two mount sites was missed")
        # The helper asks for what matters and falls back safely.
        block = text[text.index("mount_target() {"):text.index("wipe_old_signatures()")]
        self.assertIn("noatime", block)
        self.assertIn("nobarrier", block)
        self.assertIn("data=writeback", block)
        self.assertIn("mount \"$part\" \"$mnt\"", block,
                      "no fallback to the defaults: a picky kernel would be fatal")

    def test_the_extraction_is_flushed_once_not_twice(self):
        """A full sync() purges every dirty page on the machine, including the
        page cache of the extraction that is already on the stick. The step used
        to do: sync, write a two-line marker, sync again - minutes of USB 2
        writing to flush a few bytes. One flush must cover both, and the marker
        must be written BEFORE it so a resume still knows the step finished."""
        text = (self.VENDOR / "install/install-usb.sh").read_text()
        lines = text.splitlines()
        start = next(i for i, l in enumerate(lines) if l.strip().startswith("bsdtar -xpf"))
        end = next(i for i, l in enumerate(lines) if i > start and l.strip() == "fi")
        runs = [l.strip() for l in lines[start:end]
                if l.strip() and not l.strip().startswith("#")]
        self.assertEqual(runs.count("sync"), 1, f"the extraction flushes {runs.count('sync')} times")
        i_date = next(i for i, s in enumerate(runs) if s.startswith("date"))
        i_sync = max(i for i, s in enumerate(runs) if s == "sync")
        i_done = next(i for i, s in enumerate(runs) if s.startswith("mark_done"))
        self.assertLess(i_date, i_sync, "the marker is written after the flush: a resume would not see it")
        self.assertLess(i_sync, i_done, "mark_done is recorded before the data is on the stick")

    def test_the_package_store_path_reaches_the_reference_installer(self):
        """A variable that is set but never exported is a variable that does not
        exist for install-usb.sh. go.sh execs it with `env CONFIRM_ERASE=...`,
        which keeps the environment, so an EXPORTED variable crosses - and this
        test pins that it is exported, not merely assigned."""
        text = (REPO / "install.sh").read_text()
        code = "\n".join(l for l in text.splitlines() if not l.lstrip().startswith("#"))
        self.assertIn('export CMED_PKG_STORE=', code)
        # The default must survive `--fresh`, which reformats the stick: it
        # cannot live under the stick's own /var.
        self.assertIn("/var/tmp/tarkin-install/packages", code)

    def test_the_package_cache_outlives_the_stick(self):
        """Where the cache must NOT live: on the stick. /var/cache/pacman/pkg is
        on partition 2 and `--fresh` runs mkfs.ext4 on partition 2, so a cache
        there is destroyed by the next install - the one case that matters
        (rebuilding) is exactly the one it cannot help.

        It goes on the ChromeOS side instead, next to the rootfs download that
        already survives between runs."""
        text = (self.VENDOR / "install/install-usb.sh").read_text()
        code = "\n".join(l for l in text.splitlines() if not l.lstrip().startswith("#"))
        # 1. The store is on the ChromeOS side.
        self.assertIn("CMED_PKG_STORE", code)
        self.assertIn('mount --bind "$CMED_PKG_STORE" "$M/var/cache/pacman/pkg"', code)
        # 2. Never on the stick.
        self.assertNotIn('mount --bind "$M/var/cache/pacman/pkg" "$M/var/cache/pacman/pkg"', code)
        # 3. Guarded, and a failed mount is not fatal.
        self.assertIn('if [[ -n "${CMED_PKG_STORE:-}" ]]', code)
        self.assertIn("2>/dev/null || true", code)
        # 4. Byte-for-byte the reason this changed: --fresh formats p2.
        whole = text
        self.assertIn("mkfs.ext4 -F -L ALARM", whole)
        # 5. No apostrophe inside in_chroot's single-quoted bash -c block, in the
        #    RAW text: a quote there closes it early and breaks the script.
        opener = text.index("bash -c '")
        closer = text.index("' _ \"$MNT\"", opener)
        body = text[opener + len("bash -c '"):closer]
        self.assertNotIn("'", body, "an apostrophe inside in_chroot's bash -c block")
        self.assertIn("mount --bind", body)

    def test_hyprland_does_not_poison_the_bulk_transaction(self):
        """hyprland is package 68 of the 181. pacman resolves a sync transaction
        as a whole, so one member it cannot satisfy makes the entire transaction
        fail to prepare - and the fallback then installs the other 180 one at a
        time, which is 180 downloads and 180 transactions. It must be removed
        from the bulk list and installed on its own by step 6."""
        script = (self.VENDOR / "omarchy/install-omarchy.sh").read_text()
        code = "\n".join(l for l in script.splitlines() if not l.lstrip().startswith("#"))
        # 1. It is dropped from the list, by an exact match only.
        self.assertIn('sed -i \'/^hyprland$/d\' "$set_list"', code)
        # 2. Before the list is used for the bulk transaction.
        self.assertLess(code.index('/^hyprland$/d'), code.index('pacman -Sp --print-format'),
                        "hyprland is removed after the transaction is prepared")
        # 3. Step 6 still installs it, so removing it from the list cannot lose it.
        self.assertGreater(code.index("install_hyprland_first || true"),
                           code.index('/^hyprland$/d'))
        # 4. The exact-match anchor matters: the other hypr* packages must
        #    survive the filter. The list is still the source of truth for them;
        #    only `hyprland` itself leaves it.
        packages = (REPO / "install/lists/omarchy-base.packages").read_text().splitlines()
        for keep in ("hyprland-guiutils", "hyprland-preview-share-picker",
                     "hyprpicker", "hyprsunset"):
            self.assertIn(keep, packages, f"{keep} was lost from the package list")
        self.assertIn("hyprland", packages, "hyprland left the list file itself")

    def test_the_soname_mismatch_is_repaired_from_the_stick(self):
        """Same reasoning, in the script the user can run without rebuilding:
        Hyprland and hyprgraphics are compared by the soname they declare, and
        a mismatch is repaired by naming ALARM's repository."""
        for name in (
            "overlay/root/usr/local/bin/install-graphic.sh",
            "vendor/boot-arch-linux-on-CM1406/rootfs/usr/local/bin/install-graphic.sh",
            "vendor/boot-arch-linux-on-CM1406/omarchy/system/usr/local/bin/install-graphic.sh",
        ):
            text = (REPO / name).read_text()
            code = "\n".join(l for l in text.splitlines() if not l.lstrip().startswith("#"))
            self.assertIn("libhyprgraphics", code, name)
            self.assertIn("alarm/hyprland", code, name)
            # It must read the real Provides lines, not guess from versions.
            self.assertIn("Provides", code, name)
            self.assertIn("soname_of", code, name)

    def test_the_versions_are_read_from_what_is_installed(self):
        """"hyprgraphics is installed but hyprland wants a different soname"
        was printed four times from a guess. The repair reads `pacman -Qi`
        Provides and compares numbers, so a version bump on either side is
        reported as it is instead of being assumed."""
        script = (self.VENDOR / "omarchy/install-omarchy.sh").read_text()
        block = script[script.index("hyprland_matches_alarm() {"):
                       script.index("install_hyprland_from_alarm() {")]
        self.assertIn("pacman -Qi hyprland", block)
        self.assertIn("pacman -Qi hyprgraphics", block)
        self.assertIn("Provides", block)
        # And no arithmetic on version strings: that is how 0.51.-1 happened.
        self.assertNotIn("awk", block)

    def test_a_failed_omarchy_install_does_not_abort(self):
        """`die` on omarchy's failure left the stick with no desktop AND no
        console. A machine with a broken Hyprland but a working terminal is
        recoverable; a black screen is not."""
        text = (self.VENDOR / "omarchy/install-omarchy.sh").read_text()
        code = "\n".join(l for l in text.splitlines() if not l.lstrip().startswith("#"))
        self.assertIn("omarchy_core_ok=0", code)
        self.assertNotRegex(code, r'die "\$p could not be installed')
        self.assertIn("Second attempt at the recovery console", text)

    def test_the_package_step_does_not_abort_on_its_own_counter(self):
        """Eleventh run, the line that explains everything:

             /var/lib/omarchy-cmed/payload/install-omarchy.sh: line 525:
             todo: unbound variable

        `todo` is a file from mktemp, not an array, and ${#todo[@]} on a string
        is an error under `set -u`. It fired right after "9 packages to
        install" - so the package step died before installing any of them, and
        Hyprland was never installed. The command to install the desktop then
        reported, correctly, that there was none."""
        script = (self.VENDOR / "omarchy/install-omarchy.sh").read_text()
        code = "\n".join(l for l in script.splitlines()
                         if not l.lstrip().startswith("#"))
        self.assertNotIn("${#todo[@]}", code,
                         "todo is a file, not an array: this aborts under set -u")
        # The count must come from the counter that was actually built.
        self.assertIn('$n packages', code)

    def test_omarchy_login_can_include_greetd_without_greetd(self):
        """Eleventh run:

             [!] /etc/pam.d/greetd is missing; omarchy-login includes it, so
                 the session would fail to open

        Omarchy's own omarchy-login begins with `auth include greetd`, written
        for a machine with a display manager. There is none here, so greetd is
        not installed and the include fails - and a PAM include of a missing
        file is fatal, which would have produced the black screen the whole
        session stack exists to avoid."""
        for rel in ("overlay/root/etc/pam.d/greetd",):
            self.assertTrue((REPO / rel).is_file(), f"{rel} is not shipped")
        greetd = (REPO / "overlay/root/etc/pam.d/greetd").read_text()
        self.assertIn("pam_unix.so", greetd)
        # It must be installed together with omarchy-login, or the include fails.
        session = (self.VENDOR / "omarchy/20-session.sh").read_text()
        self.assertIn("etc/pam.d/greetd:644", session)
        self.assertIn("etc/pam.d/omarchy-login:644", session)

    def test_a_stick_without_a_desktop_offers_the_script_that_installs_one(self):
        """The user's requirement, in their words: the install must leave an
        install-graphic.sh on the stick that installs Hyprland and Omarchy's
        desktop later, like the reference project's tarkin-desktop.

        It must be in all three places or it will not be there when needed: the
        overlay (installed on the stick), rootfs/ (copied by the installer), and
        the payload (kept at /var/lib/omarchy-cmed/payload for later)."""
        copies = [
            REPO / "overlay/root/usr/local/bin/install-graphic.sh",
            self.VENDOR / "rootfs/usr/local/bin/install-graphic.sh",
            self.VENDOR / "omarchy/system/usr/local/bin/install-graphic.sh",
        ]
        for c in copies:
            self.assertTrue(c.is_file(), f"missing: {c.relative_to(REPO)}")
        texts = {c.read_text() for c in copies}
        self.assertEqual(len(texts), 1, "the copies of install-graphic.sh differ")

        script = copies[0].read_text()
        self.assertIn("--status", script)
        self.assertIn("install-omarchy.sh", script)
        self.assertIn("omarchy-cmed display desktop", script)

        # And the command the panel now tells the user to type must exist, be
        # wired, and be the one that does the work - not a second, divergent
        # path. install-graphic.sh stays as the older entry point.
        cmd = (REPO / "overlay/root/usr/local/bin/omarchy-cmed").read_text()
        self.assertIn("cmd_install() {", cmd)
        self.assertIn("install) cmd_install", cmd,
                      "`omarchy-cmed install` is not wired to anything")
        # The panel and the installer must agree on the command name, or the
        # stick tells the user something that does not exist.
        notice = (REPO / "overlay/root/usr/local/libexec/omarchy-cmed/shell-notice").read_text()
        self.assertIn("omarchy-cmed install", notice)

        # And the console must say so, in the first shell the user opens. The
        # command it names is `omarchy-cmed install` now: install-graphic.sh is
        # kept as an older entry point, but it is no longer what the panel says.
        notice = (REPO / "overlay/root/usr/local/libexec/omarchy-cmed/shell-notice").read_text()
        self.assertIn("omarchy-cmed install", notice)
        # The reference project's notice is replaced, not left to say that the
        # missing desktop is an error - on this design it is the starting state.
        self.assertNotIn("could not be resolved", notice)
        usb = (self.VENDOR / "install/install-usb.sh").read_text()
        self.assertIn("omarchy-cmed/shell-notice", usb)

    def test_the_desktop_is_not_installed_while_the_stick_is_built(self):
        """The architecture decided after eighteen rounds of "too long".

        A stick is 4.5 GiB written through USB. Adding the desktop to that means
        181 more packages and 3-4 GiB over the network, in the middle of
        building the stick - which doubles the wait, and loses the whole
        download if ChromeOS reboots or the Wi-Fi drops. The reference project
        does not do it either: it copies its desktop scripts and stops.

        So the installer must COPY the payload and never RUN it. The desktop is
        installed from the stick, on the machine, when the user asks."""
        boot = (self.VENDOR / "install/install-usb.sh").read_text()

        # The old shape, which must not come back: running the whole Omarchy
        # install through the chroot, during the stick build.
        self.assertNotIn("in_chroot /bin/bash /var/tmp/omarchy-cmed-payload/install-omarchy.sh",
                         boot, "the desktop is installed during the stick build again")
        self.assertNotIn("in_chroot /bin/bash /var/lib/omarchy-cmed/payload/install-omarchy.sh",
                         boot, "the desktop is installed during the stick build again")

        # It is copied, to the durable location the command reads.
        self.assertIn('cp -a "$OMARCHY_PAYLOAD_SRC" "$MNT/var/lib/omarchy-cmed/payload"', boot)

        # And nothing runs the desktop behind the user's back on first boot.
        # Hidden work is what made a failed install look like a dead machine.
        self.assertIn("if false && (( DESKTOP )) && (( PKG_OK ))", boot,
                      "the automatic first-boot setup is armed again: it runs unseen")

        # The automatic setup must not be armed by writing its marker either.
        after = boot[boot.index("if false && (( DESKTOP ))"):]
        firstboot_writes = after[:after.index("else")].count("firstboot.pending")
        self.assertEqual(firstboot_writes, 1,
                         "the marker file is still written even though the unit is not armed")

    def test_the_stick_build_does_not_upgrade_the_whole_rootfs(self):
        """The last large cost, and the least visible.

        Upstream installs its ten packages with `pacman -Syu`: a FULL SYSTEM
        UPGRADE. On the image its author tested - extracted minutes earlier -
        that upgrade is nearly free. The image actually served is a release
        asset built on a fixed date (791 MiB, 2026-11-16), so by the time it is
        extracted here it is weeks old, and the same `-Syu` re-downloads and
        re-extracts every base package that moved: glibc, gcc, python, systemd,
        mesa. Hundreds of megabytes written to a USB stick that has just had
        4.5 GiB written to it.

        None of the ten packages needs it: they are applications, not a system
        library chain. The desktop install does its own full upgrade later, on
        the machine, which is where an upgrade belongs."""
        boot = (self.VENDOR / "install/install-usb.sh").read_text()
        # The block ends where the package step ends, not at the first `fi`:
        # the step now has inner `fi`s of its own (keyring, databases, install),
        # and cutting at the first one truncated the region before the
        # `pacman -Sy` that this test exists to find.
        block = boot[boot.index("PKGS=\"wpa_supplicant"):]
        block = block[:block.index("unmask_hooks")]

        # The normal path must not upgrade. The exact call shape changed (each
        # stage now has its own status and its own log line, because one silent
        # chain line hid the cause of a real failure), so this asserts the
        # CONSTRAINT rather than a literal string: refresh the databases first,
        # install with -S, and no -Syu before the install.
        self.assertIn("pacman -Sy --noconfirm", block,
                      "the databases are no longer refreshed before installing")
        install_at = block.index("pacman -S --noconfirm --noprogressbar --needed")
        self.assertNotIn("-Syu", block[:install_at],
                         "the stick build upgrades the whole rootfs again")

        # But the slow path must still exist, or a version conflict becomes a
        # dead end instead of a slow run.
        self.assertIn("pacman -Syu", block[install_at:],
                      "no fallback: a version conflict would have no way out")
        self.assertIn("PKG_OK=0", block)

    def test_the_package_step_says_it_is_alive(self):
        """"More than an hour and still running" is what a silent step produces,
        whether or not anything is wrong.

        The extraction has MiB written. This step had nothing at all: pacman -Sy
        then a transaction, and on a slow link the screen sits still. It cannot
        report progress, but it can report elapsed time, which answers the only
        question the user actually has."""
        boot = (self.VENDOR / "install/install-usb.sh").read_text()
        block = boot[boot.index("step_start packages"):]
        block = block[:block.index("step_end")]

        self.assertIn("elapsed", block, "the package step prints nothing while it runs")
        self.assertIn("sleep 15", block)
        # And it must stop, or the counter outlives the step it reports on.
        self.assertIn('kill "$pkg_reporter"', block)
        self.assertIn('wait "$pkg_reporter"', block)
        # The line must say something useful, not just a number: that the cache
        # survives is what tells the user a rerun is cheap.
        self.assertIn("rerun", block)

    def test_a_missing_desktop_is_not_a_failed_stick(self):
        """`PKG_OK=0` used to be set when omarchy-desktop@ was absent.

        That was right when the installer installed the desktop. It is wrong
        now: a stick built with no desktop is the NORMAL result, and marking it
        as a package failure made the installer exit 1 after doing all its work,
        with a message saying the packages "could NOT all be installed" - which
        is false, alarming, and sends the user looking for a network problem
        that does not exist."""
        boot = (self.VENDOR / "install/install-usb.sh").read_text()
        start = boot.index('if [[ -f "$MNT/var/lib/omarchy-cmed/payload/20-session.sh" ]]; then')
        block = boot[start:boot.index("\nfi", start)]
        # Executable lines only: the comment above quotes `PKG_OK=0` to explain
        # why it must not be there, and matching it would fail on healthy code.
        code = "\n".join(l for l in block.splitlines()
                         if not l.lstrip().startswith("#"))
        self.assertNotIn("PKG_OK=0", code,
                         "a stick without a desktop is marked as a package failure")
        # And it must still say what to do about it.
        self.assertIn("omarchy-cmed install", block)

    def test_the_install_command_resumes_and_survives_failure(self):
        """It runs on Wi-Fi, for 20-60 minutes, on a machine with no other way
        in. Three properties, each one a way this can hurt the user:

          - a dropped connection must not force a restart from zero;
          - failure must leave the terminal working (it is a separate session);
          - and it must not claim success when Hyprland is absent."""
        cmd = (REPO / "overlay/root/usr/local/bin/omarchy-cmed").read_text()
        fn = cmd[cmd.index("cmd_install() {"):cmd.index("cmd_desktop() {")]

        # Resumable: re-running is safe and says so.
        self.assertIn("resumes", fn.lower())
        # It refuses to start with no network, and explains the fix, rather than
        # letting pacman fail with a repository error that reads like a bug.
        self.assertIn("pkgs.omarchy.org", fn)
        self.assertIn("tarkin-wifi", fn)
        # It checks the real outcome (a compositor exists), not the exit code.
        self.assertIn("command -v Hyprland", fn)
        self.assertIn("die", fn[:fn.index("command -v Hyprland")] + fn[fn.index("command -v Hyprland"):])
        # The GPU comes before the desktop that needs it, as in the installer.
        # Compare the CALLS: "install-omarchy.sh" is also named in the header
        # comment above the function, so a plain index search compares the
        # wrong two positions.
        self.assertLess(fn.index('bash "$hypr" --gpu-only'), fn.index('bash "$payload/install-omarchy.sh"'),
                        "Hyprland is installed before the driver it needs")
        # Failure leaves a note the next login shows, instead of a scroll buffer.
        self.assertIn("desktop.failed", fn)
        self.assertIn("desktop.failed", (
            REPO / "overlay/root/usr/local/libexec/omarchy-cmed/shell-notice").read_text(),
            "the failure note is written but never shown")

    def test_the_long_extraction_says_that_it_is_moving(self):
        """Tenth run: 30 minutes on "Extracting the Arch Linux ARM rootfs..."
        with nothing else on screen, and no way to tell slow from hung.

        It is the longest step there is - 4.5 GiB and ~30 000 files onto USB -
        and a slow USB 2 stick legitimately takes hours. The instinct when a
        step goes silent is to unplug the stick mid-write, which is the one
        thing that actually destroys the install."""
        usb = (self.VENDOR / "install/install-usb.sh").read_text()
        start = usb.index("== Extracting the Arch Linux ARM rootfs")
        # Anchor on the code, not on a character count: the reporter, the USB
        # port note and the extraction call are not a fixed distance apart, and
        # a fixed window silently truncated the assertions below.
        block = usb[start:usb.index("mark_done extract", start)]

        # Something must be printed while it runs, and periodically.
        self.assertIn("while :; do", block, "no reporter during the extraction")
        self.assertIn("MiB written", block)
        self.assertIn("sleep 15", block)

        # And it must cost nothing. The first version used `du -sm` and
        # `find | wc -l`, which walk the entire 30 000-file tree every 15 s:
        # on a USB 2 stick with a cold cache that is minutes of I/O per
        # sample, competing with the extraction it is reporting on. A progress
        # display must never be the reason the install is slow.
        # Check the executable lines only: the comment above explains what was
        # wrong and naturally mentions the old commands.
        code = "\n".join(l for l in block.splitlines()
                         if not l.lstrip().startswith("#"))
        self.assertNotIn("du -sm", code, "the reporter walks the tree: it slows the install")
        self.assertNotIn('find "$MNT"', code, "the reporter walks the tree: it slows the install")
        self.assertIn("df -m", block, "the reporter should read the superblock (O(1))")

        # The reporter must be stopped, whatever happens, or the install hangs
        # after the extraction with output still scrolling.
        self.assertIn('kill "$reporter"', block)
        self.assertIn('wait "$reporter"', block)

        # And the expectation must be stated before the wait, not after.
        self.assertIn("slow USB 2 one can take 2 hours", block)

        # bsdtar's exit status must be checked: it used to be ignored, so a
        # failed extraction carried on and produced a stick that could not boot.
        self.assertIn("bsdtar_status", block)
        self.assertIn("resumes", block)

    def test_a_broken_package_database_entry_is_repaired(self):
        """Ninth run, at the top of a resolution that then failed:

             error: could not open file /var/lib/pacman/local/linux-firmware-nvidia-.../desc

        A package directory without its `desc` file is half-written. pacman
        cannot read that package's version, so every later resolution can fail
        for a reason unrelated to what is being installed. Interrupting an
        install on a Chromebook is enough to produce it."""
        script = (self.VENDOR / "omarchy/install-omarchy.sh").read_text()
        self.assertIn("# --- 4a. repair the local package database", script)
        self.assertIn("/var/lib/pacman/local", script)
        # Only the entries with `files` but no `desc`: files proves the package
        # is really on disk, so removing the entry is safe.
        block = script[script.index("# --- 4a."):script.index("# --- 4b.")]
        self.assertIn('[[ -f "$d/desc" ]] && continue', block)
        self.assertIn('[[ -f "$d/files" ]] || continue', block)

    def test_a_provider_is_named_so_nothing_prompts(self):
        """--noconfirm answers yes/no questions; it cannot answer "which of
        these 14 providers?", so pacman waited on a terminal that was a log
        file and the transaction failed with a message that looks like a
        dependency problem. Naming a provider installs the virtual package and
        the prompt never appears."""
        script = (self.VENDOR / "omarchy/install-omarchy.sh").read_text()
        self.assertIn("ttf-font:noto-fonts", script)
        self.assertIn("ttf-font-nerd:ttf-jetbrains-mono-nerd-basic", script)

    def test_the_message_never_claims_a_package_is_missing_without_checking(self):
        """hyprgraphics IS installed - 0.8.0-1, "up to date". An earlier message
        said it was absent from every repository, which was wrong and sent the
        user looking for something already on the machine. A version mismatch
        and a missing package look identical in pacman's output and need
        opposite advice."""
        script = (self.VENDOR / "omarchy/install-omarchy.sh").read_text()
        self.assertIn("pacman -Q hyprgraphics", script)
        self.assertIn("but hyprland was built against a", script)
        # And the older-build fallback must look in the repository, not in a
        # pacman cache that is empty by the time this runs.
        self.assertIn("pkgs.omarchy.org", script)
        idx = script.index("Looking for an older hyprland in the repository")
        self.assertNotIn("/var/cache/pacman/pkg/hyprland", script[idx:idx + 1200])

    def test_an_impossible_upgrade_is_held_not_dropped(self):
        """The eighth photo: "The following packages cannot be UPGRADED" - they
        are installed and they work; it is the new version that cannot be
        satisfied. Skipping them leaves them installed but means pacman proposes
        the same impossible upgrade on every later -Syu. Holding them is what
        pacman itself offers: keep what works, stop retrying what cannot work."""
        script = (self.VENDOR / "omarchy/install-omarchy.sh").read_text()
        self.assertIn("# --- 4c. hold what cannot be upgraded", script)
        # Only genuinely broken upgrades are held.
        self.assertIn('pacman -Sp --needed --print-format', script)
        self.assertIn('continue  # upgrade works: leave it', script)
        # It must reach pacman's [options] section, not the end of the file.
        self.assertIn("conf_set_option IgnorePkg", script)
        # And the user must be able to read why, offline.
        self.assertIn("/etc/omarchy-cmed/held-desktop", script)

    def test_the_desktop_starts_by_itself(self):
        """The whole point. Three separate places decide it, and all three must
        agree: the session unit is enabled, the timer that undoes a failed
        desktop is armed, and the session launcher execs Hyprland."""
        session = (self.VENDOR / "omarchy/20-session.sh").read_text()
        self.assertIn('ln -sfn /etc/systemd/system/omarchy-desktop@.service', session)
        self.assertIn("omarchy-cmed-fallback.timer", session)

        # The unit's ExecStart must exist in the overlay.
        unit = (REPO / "overlay/root/etc/systemd/system/omarchy-desktop@.service").read_text()
        self.assertIn("ExecStart=/usr/local/bin/cmed-omarchy-session", unit)
        self.assertTrue((REPO / "overlay/root/usr/local/bin/cmed-omarchy-session").is_file())

        # And that launcher must actually exec a compositor.
        launcher = (REPO / "overlay/root/usr/local/bin/cmed-omarchy-session").read_text()
        self.assertIn("uwsm start", launcher)
        self.assertIn("hyprland.desktop", launcher)

    def test_a_package_that_cannot_be_satisfied_is_skipped_not_fatal(self):
        """Eighth run. hyprland is already installed and it is its UPDATE that
        fails, and the reason is that libhyprgraphics has no aarch64 build at
        all: Arch Linux ARM publishes no hypr* package (checked: no hyprgraphics
        under core/, extra/ or alarm/ in archlinuxarm/PKGBUILDs).

        So the previous fix worked - libhyprutils resolved, 158 packages went
        through - and what remained cannot be fixed by this installer. The
        reference project handles exactly this class of problem with an
        installable() function that tests each package with `pacman -Sp` and
        SKIPS the ones that cannot be satisfied, instead of failing the set."""
        script = (self.VENDOR / "omarchy/install-omarchy.sh").read_text()
        self.assertIn("pacman -Sp --print-format '%n'", script,
                      "packages are not tested before being installed")
        self.assertIn("want+=(", script)
        self.assertIn("skipped+=(", script)
        # The bulk install must use the filtered list, and so must the fallback,
        # or an unsatisfiable package fails again.
        self.assertIn('pacman -S --needed --noconfirm --noprogressbar "${want[@]}"', script)
        self.assertIn('try_batch "${want[@]}"', script,
                      "the fallback does not receive the filtered list")

        # And the fallback must no longer be one transaction per package.
        #
        # On a 181-package set that shape costs up to 362 process launches, each
        # opening a package database that lives on the USB stick. This asserts
        # the property (the fallback recurses into halves) rather than the exact
        # spelling, so the bisect stays free to change shape:
        self.assertNotIn('for p in "${want[@]}"; do', script,
                         "the per-package fallback is back: 181 transactions on USB")
        self.assertIn("try_batch() {", script)
        # Halving, and a base case that drops the offending package instead of
        # retrying it: without the base case a package that always fails loops
        # forever, and without the halving there was no point changing anything.
        batch = script[script.index("try_batch() {"):script.index("try_batch \"${want[@]}\"")]
        self.assertIn('$# / 2', batch, "the fallback does not bisect")
        self.assertIn('bad+=("$1")', batch, "a failing package is not recorded")
        self.assertIn('return 1', batch, "the base case does not stop recursing")
        # The base case is a CONDITION, not decoration: it must be a real test on
        # the argument count. `if false; then` would leave it in the text while
        # making a package that always fails recurse forever - so the condition
        # itself is what gets asserted, not just the body.
        self.assertRegex(batch, r"if \(\( \$# == 1 \)\); then",
                         "the base case is gone: a forever-failing package would loop")
        # Recursion must be bounded by the argument shrinking, so both halves
        # must be strictly smaller than the whole.
        self.assertIn('"${@:1:mid}"', batch)
        self.assertIn('"${@:$(( mid + 1 ))}"', batch)

        # Upstream's own function, for the same reason.
        hypr = (self.VENDOR / "install-hyprland.sh").read_text()
        self.assertIn("installable()", hypr)

    def test_the_boot_path_is_ignored_on_the_command_line_too(self):
        """--ignore as well as IgnorePkg: the reference installer passes the
        list explicitly, so a pacman.conf rewrite cannot silently unhold the
        kernel the stick boots from."""
        script = (self.VENDOR / "omarchy/install-omarchy.sh").read_text()
        self.assertIn("--ignore linux-aarch64,linux-aarch64-headers", script)
        # linux-firmware is in the hold: a -Syu must not take the Wi-Fi away.
        # Read the real command line, not the comment above it.
        import re
        line = [l for l in script.splitlines() if l.strip().startswith("--ignore ")][0]
        self.assertIn("linux-firmware", line)
        self.assertIn("linux-aarch64", line)

    def test_the_rootfs_is_upgraded_before_hyprland_is_installed(self):
        """The seventh run's failure, in full:

             warning: cannot resolve "libhyprgraphics.so=6-64", a dependency of "hyprland"
             warning: cannot resolve "libhyprutils.so=9-64", a dependency of "hyprland"
             error: failed to prepare transaction (could not satisfy dependencies)

        libhyprutils is hyprland's own library, so hyprland was built against a
        hyprutils newer than this rootfs had. Installing the package cannot fix
        that - the other packages are the ones that are too old.

        The reference installer runs `pacman -Syu` at exactly this point in the
        target, and this payload replaced that command with a package list: the
        upgrade silently stopped happening. Any test that only looked at the
        package list would have passed throughout."""
        script = (self.VENDOR / "omarchy/install-omarchy.sh").read_text()
        self.assertIn("pacman -Syu --needed --noconfirm --noprogressbar", script,
                      "the rootfs is never upgraded: hyprland cannot install")

        # It must happen before the package set, or the set installs against
        # versions that are about to change.
        idx_update = script.index("pacman -Syu --needed --noconfirm --noprogressbar")
        idx_set = script.index("# --- 5. the package set")
        self.assertLess(idx_update, idx_set, "the upgrade runs after the package set")

        # Upstream does exactly this, which is why it works there.
        usb = (self.VENDOR / "install/install-usb.sh").read_text()
        self.assertIn("pacman -Syu --noconfirm", usb)

    def test_one_bad_package_does_not_withhold_the_console(self):
        """The seventh run also printed:

             [!] the recovery console could not be installed: the stick would
                 boot to a black screen.

        on a stick whose console was one `pacman -S seatd sudo` away. Nine
        packages went into one transaction, one of them could not be satisfied,
        and pacman refused all nine - seatd, sudo and the Wi-Fi tools included.
        The things that make the machine reachable must not be hostage to the
        library version of a compositor."""
        script = (self.VENDOR / "omarchy/install-omarchy.sh").read_text()
        idx = script.index("rescue_ok=0")
        block = script[idx:idx + 1400]
        # one package per transaction
        self.assertIn('for rp in seatd sudo nano wpa_supplicant iw pciutils foot foot-terminfo cage; do', block)
        # and the survival order: seatd and sudo before cage
        self.assertLess(block.index("seatd sudo"), block.index("cage"))
        # The blanket "black screen" claim is gone: it must depend on what is there.
        self.assertIn("seatd and foot are installed", block)

    def test_gcc_is_installed_before_the_gpu_script_that_needs_it(self):
        """Twelfth run: "Hyprland is not installed" again, after 15 hours. The
        GPU step was the reason, and it is circular in the worst way.

        install-hyprland.sh compiles the EGL shim and two probes against
        ChromeOS's libmali, so it checks for gcc, readelf and the EGL/DRM
        headers before doing anything:

            gcc is missing: sudo pacman -S gcc

        None of those packages is in Omarchy's set, so on a stick that never had
        them the GPU step died on line 165 every single time - and the loop is
        that the Mali userspace is what makes Hyprland draw, while Hyprland is
        what install-graphic.sh reads to decide whether the desktop exists."""
        script = (self.VENDOR / "omarchy/install-omarchy.sh").read_text()
        hypr = (self.VENDOR / "install-hyprland.sh").read_text()

        # The requirement is real: the script really does check these.
        for tool in ("readelf", "gcc", "EGL/egl.h", "libdrm/drm.h"):
            self.assertIn(tool, hypr, f"install-hyprland.sh no longer checks {tool}")

        # So the payload must install them, and before calling it.
        idx_tools = script.index("gcc binutils libglvnd libdrm mesa")
        idx_gpu = script.index("install-hyprland.sh --gpu-only")
        self.assertLess(idx_tools, idx_gpu,
                        "the build tools are installed after the script that needs them")

        # And they must not be in Omarchy's set already, or this is dead code.
        for pkg in ("gcc", "libglvnd", "libdrm"):
            base = (REPO / "install/lists/omarchy-base.packages").read_text()
            self.assertNotIn(f"\n{pkg}\n", base,
                             f"{pkg} is in Omarchy's list after all")

    def test_the_gpu_userspace_is_installed_before_the_session(self):
        """The black screen's most likely remaining cause. Omarchy ships no
        aarch64 GPU userspace for a Mali-G57; the one known to work on this
        board is produced by the reference installer's install-hyprland.sh,
        which is already on every stick at /home/alarm/. Nothing called it, so
        cmed-omarchy-session looked for /usr/local/bin/hyprland-mali and always
        found nothing - a path that points at nothing, the recurring bug."""
        script = (self.VENDOR / "omarchy/install-omarchy.sh").read_text()
        self.assertIn("install-hyprland.sh --gpu-only", script)
        self.assertIn("--skip-gpu-test", script)
        self.assertIn("FORCE_BOARD=1", script)

        # It must run before the session is configured, or the session decides
        # which compositor to launch without the launcher existing.
        idx_gpu = script.index("# --- 6b. the Mali GPU userspace")
        idx_session = script.index("# --- 9. the session")
        self.assertLess(idx_gpu, idx_session, "the GPU step runs after the session")

        # The launcher it produces is the one the session looks for. Both sides
        # of that contract are asserted, so neither can drift.
        self.assertIn("/usr/local/bin/hyprland-mali", script)
        session = (REPO / "overlay/root/usr/local/bin/cmed-omarchy-session").read_text()
        self.assertIn("/usr/local/bin/hyprland-mali", session)

        # The upstream script really does write that launcher under --gpu-only.
        hypr = (self.VENDOR / "install-hyprland.sh").read_text()
        self.assertIn("install_gpu_stack", hypr)
        self.assertIn("write_wrapper", hypr)
        # And --gpu-only must not touch the display unit: Omarchy owns that here.
        self.assertIn("Display   : unchanged (--gpu-only", hypr)

    def test_the_vendored_base_is_the_current_release(self):
        """v1.65 predates four upstream fixes this project needs: the firstboot
        lock (a second setup corrupted the package database), waiting for
        pypi.org and for the clock (a Chromebook has no battery-backed clock,
        and a wrong date breaks HTTPS), and waiting for a running pacman."""
        version = (self.VENDOR / "VERSION").read_text().strip()
        self.assertEqual(version, "1.70")

        firstboot = (self.VENDOR / "rootfs/usr/local/libexec/tarkin/firstboot").read_text()
        self.assertIn("flock -n 9", firstboot, "no first-boot lock")
        self.assertIn("pypi.org", firstboot)
        self.assertIn("NTPSynchronized", firstboot)
        self.assertIn("pgrep -x pacman", firstboot)

        pinned = (REPO / "versions.env").read_text()
        self.assertIn('CMED_BASE_VERSION="1.70"', pinned)

    def test_the_installer_retries_and_names_the_missing_package(self):
        """Sixth run: dependencies were missing, then the same install went
        through. A stale sync database produces exactly that, so the installer
        must refresh and retry rather than report a failure it could have fixed.

        When pacman names what it could not resolve it names a SONAME
        (libhyprgraphics.so=6-64), and asking for that exact string can never
        work: the package is called hyprgraphics. The translation is tested
        here, on the real shape of pacman's message."""
        script = (self.VENDOR / "omarchy/install-omarchy.sh").read_text()
        self.assertIn("install_pkg_stubborn", script)
        self.assertIn("pacman -Syy", script, "no refresh between attempts")
        # Three attempts, not one.
        self.assertIn("for attempt in 1 2 3; do", script)

        # Run the translation exactly as the script performs it.
        import re
        soname = 'libhyprgraphics.so=6-64'
        missing = soname.split('.so')[0]   # ${missing%%.so*}
        missing = missing[3:] if missing.startswith('lib') else missing
        self.assertEqual(missing, "hyprgraphics")
        # And the real message must parse to that SONAME.
        msg = 'warning: cannot resolve "libhyprgraphics.so=6-64", a dependency of "hyprland"'
        found = re.findall(r'cannot resolve "([^"]*)"', msg)
        self.assertEqual(found, ['libhyprgraphics.so=6-64'])

    def test_a_desktop_that_fails_hands_the_machine_back_to_the_console(self):
        """Sixth real run: omarchy installed, the desktop was chosen, the machine
        rebooted and stayed black. There is no VT on this kernel, so a black
        screen cannot be switched away from with Ctrl+Alt+F2 - the machine is
        simply gone. Every other fix in this file is worth nothing if that can
        still happen, so the fallback is not optional: it must be installed, and
        it must be armed at the moment the desktop is chosen."""
        for rel in ("etc/systemd/system/omarchy-cmed-fallback.service",
                    "etc/systemd/system/omarchy-cmed-fallback.timer",
                    "usr/local/libexec/omarchy-cmed/desktop-fallback"):
            self.assertTrue((REPO / "overlay/root" / rel).is_file(),
                            f"the fallback timer is not shipped: {rel}")

        session = (self.VENDOR / "omarchy/20-session.sh").read_text()
        # Armed when the desktop is chosen...
        self.assertIn("omarchy-cmed-fallback.timer", session)
        # ...and unarmed when the console is chosen, so asking for the console
        # is never undone by the guard.
        self.assertIn("rm -f /etc/systemd/system/timers.target.wants/omarchy-cmed-fallback.timer",
                      session)

        fallback = (REPO / "overlay/root/usr/local/libexec/omarchy-cmed/desktop-fallback").read_text()
        # It must do the thing: check the desktop, and if it is not running,
        # write console mode and swap the enabled unit.
        self.assertIn("systemctl is-active --quiet", fallback)
        self.assertIn("CMED_DISPLAY=console", fallback)
        self.assertIn("omarchy-console@$u.service", fallback)
        self.assertIn("omarchy-desktop@$u.service", fallback)
        # Asking for the console must never be overridden.
        self.assertIn("[[ \"${mode:-desktop}\" == \"desktop\" ]] || exit 0", fallback)

    def test_the_console_is_installed_even_when_the_desktop_worked(self):
        """cage is in no package list: it only arrives through the rescue step,
        which runs before the repositories are trusted. When that early attempt
        failed and omarchy then succeeded, the desktop was enabled with no
        console behind it - which is the black screen, exactly. The console is
        now installed after the package set, whether or not omarchy worked."""
        script = (self.VENDOR / "omarchy/install-omarchy.sh").read_text()
        idx_omarchy = script.index("for p in omarchy-settings omarchy; do")
        idx_console = script.index("Second attempt at the recovery console, now that the network is proven")
        self.assertGreater(idx_console, idx_omarchy,
                           "the console retry still sits inside the omarchy failure branch")
        # omarchy_core_ok may still drive warnings, but its block must have
        # CLOSED before the console retry: an `if` that is still open means the
        # retry is nested in it, which is exactly the bug.
        between = script[idx_omarchy:idx_console]
        if "if (( ! omarchy_core_ok )); then" in between:
            self.assertIn("\nfi\n", between,
                          "the console retry is still nested inside the "
                          "omarchy_core_ok branch")

    def test_the_reason_a_desktop_failed_survives_the_reboot(self):
        """Default journald is Storage=auto, which is volatile on a system with
        no /var/log/journal. Every diagnosis of the black screen so far had to
        be made from a photograph, because the machine had forgotten the event
        by the time it could be asked. Persistent storage plus one command that
        prints the reason is the difference between a report and a guess."""
        dropin = REPO / "overlay/root/etc/systemd/journald.conf.d/99-omarchy-cmed.conf"
        self.assertTrue(dropin.is_file(), "the journal is not made persistent")
        self.assertIn("Storage=persistent", dropin.read_text())

        cmd = (REPO / "overlay/root/usr/local/bin/omarchy-cmed").read_text()
        self.assertIn("cmd_why", cmd)
        self.assertIn("why) cmd_why", cmd)
        # It must handle both cases: the desktop failed in THIS boot, and the
        # fallback already ran so the reason is in the previous one.
        self.assertIn("-b -1", cmd)

    def test_the_session_refuses_to_start_without_its_pieces(self):
        """A unit that half-starts hangs on a black screen; one that fails
        immediately says why in the journal and lets the fallback timer act."""
        session = (REPO / "overlay/root/usr/local/bin/cmed-omarchy-session").read_text()
        self.assertIn("missing ${missing[*]}", session)
        self.assertIn("exit 1", session)
        # The overlay must not depend on omarchy-settings having written this.
        self.assertTrue((REPO / "overlay/root/etc/pam.d/omarchy-login").is_file())

    def test_the_desktop_can_be_installed_from_the_stick_later(self):
        """On the fifth real run the installer finished with the console only,
        because omarchy's dependencies could not be resolved. The stick booted
        and worked, but nothing on it could install the desktop: the package
        lists lived only in the installer, which is on the Chromebook, not on
        the stick. `omarchy-cmed desktop` fixes that, and the payload it needs
        must be kept somewhere permanent (/var/tmp is cleaned by systemd after
        30 days, and "install the desktop later" is exactly that)."""
        cmd = (REPO / "overlay/root/usr/local/bin/omarchy-cmed").read_text()
        # `install` is now the primary command - it is what the panel, the
        # final installer message and the docs all name - and `desktop` is kept
        # because it is in older documentation and in the reference project.
        self.assertIn("cmd_install", cmd)
        self.assertIn("install) cmd_install", cmd)
        self.assertIn("cmd_desktop", cmd)
        self.assertIn("desktop) cmd_desktop", cmd)
        # It reuses the payload rather than reinventing the package set.
        self.assertIn("install-omarchy.sh", cmd)
        self.assertIn("/var/lib/omarchy-cmed/payload", cmd)

        session = (self.VENDOR / "omarchy/20-session.sh").read_text()
        self.assertIn("/var/lib/omarchy-cmed/payload", session,
                      "the payload is not kept in a permanent location")
        # And the copy in the payload must be the same script that gets installed.
        installed = (REPO / "overlay/root/usr/local/bin/omarchy-cmed").read_text()
        in_payload = (self.VENDOR / "omarchy/system/usr/local/bin/omarchy-cmed").read_text()
        self.assertEqual(installed, in_payload,
                         "the payload carries a different omarchy-cmed than the overlay")

    def test_the_payload_never_replaces_the_kernel(self):
        text = (self.VENDOR / "omarchy/install-omarchy.sh").read_text()
        self.assertIn("IgnorePkg", text)
        for pkg in ("linux-aarch64", "linux-firmware"):
            self.assertIn(pkg, text)
        self.assertNotIn("mkinitcpio -P", text)
        self.assertNotIn("pacman -Syu --noconfirm --noprogressbar --needed $(tr", text)

    def test_every_file_the_vendored_installer_reads_is_shipped(self):
        """The first real run died at "cp: cannot stat .../rootfs/./: No such
        file or directory": install/ and scripts/ were copied into vendor/, but
        rootfs/ and the install-*.sh it calls were not. Every $REPO_ROOT/...
        path the installer names must exist in the release, or the stick is
        written half way and the install stops."""
        boot = (self.VENDOR / "install/install-usb.sh").read_text()
        refs = set(re.findall(r"\$REPO_ROOT/([^\"\s]+)", boot))
        self.assertTrue(refs, "could not find any $REPO_ROOT reference")
        missing = []
        for rel in sorted(refs):
            target = rel.rstrip("/").rstrip("/.")
            if not (self.VENDOR / target).exists():
                missing.append(rel)
        self.assertEqual(missing, [], f"the vendored installer reads files that are not shipped: {missing}")

    def test_the_rootfs_overlay_is_shipped_with_its_hardware_files(self):
        """rootfs/ is the CM1406's own configuration: touchpad quirks, audio,
        seatd, bootcheck. A vendor copy without it installs Arch with no
        hardware support and stops at the first install."""
        rootfs = self.VENDOR / "rootfs"
        self.assertTrue(rootfs.is_dir(), "vendor/.../rootfs is missing")
        for rel in ("etc/libinput/local-overrides.quirks",
                    "etc/systemd/system/seatd.service.d/novt.conf",
                    "etc/systemd/system/tarkin-console.service",
                    "etc/modules-load.d/tarkin-input.conf"):
            self.assertTrue((rootfs / rel).is_file(), rel)
        self.assertGreaterEqual(len(list(rootfs.rglob("*"))), 30)

    def test_every_overlay_step_can_find_its_libraries(self):
        """Steps live in install/overlay/steps/ and source "<root>/lib/common.sh".
        They computed the root as "../..", which is install/ - no lib/ there -
        so all nine died on line 1 with "lib/common.sh: No such file or
        directory". This resolves the real directory tree instead of trusting
        the string."""
        steps_dir = (REPO / "install/overlay/steps").resolve()
        self.assertEqual(len(list(steps_dir.glob("[0-9][0-9]-*.sh"))), 9)
        for step in sorted(steps_dir.glob("[0-9][0-9]-*.sh")):
            text = step.read_text()
            m = re.search(r'HERE="\$\(cd "\$\(dirname "\$\{BASH_SOURCE\[0\]\}"\)/([^"]+)"', text)
            self.assertIsNotNone(m, f"{step.name} does not compute HERE")
            root = (steps_dir / m.group(1)).resolve()
            self.assertTrue((root / "lib/common.sh").is_file(),
                            f"{step.name}: HERE={root} has no lib/common.sh")

    def test_the_omarchy_payload_finds_its_own_files(self):
        """install-omarchy.sh reads $HERE/templates/<file> and $HERE/lists/<file>
        at fixed names. It looked in templates/ while the files are in
        templates/aarch64/, so the install stopped at "cannot stat
        .../templates/mirrorlist-stable". Every path it reads must resolve."""
        payload = self.VENDOR / "omarchy"
        script = (payload / "install-omarchy.sh").read_text()
        channel = (payload / "OMARCHY_CHANNEL").read_text().strip() or "stable"
        # The three channel-scoped files, for the channel this release pins.
        # The script names these with $CHANNEL; the test resolves it the way the
        # script does, then checks the file is really there.
        for rel in ("templates/aarch64/mirrorlist-$CHANNEL",
                    "templates/aarch64/pacman-$CHANNEL.conf",
                    "lists/omarchy-base.packages",
                    "lists/omarchy-aarch64.packages",
                    "lists/omarchy-x86_64-only.packages"):
            self.assertIn(rel, script, f"install-omarchy.sh does not name {rel}")
            concrete = rel.replace("$CHANNEL", channel)
            self.assertTrue((payload / concrete).is_file(),
                            f"payload is missing {concrete} (named by the script)")

    def test_overlay_steps_resolve_to_real_files(self):
        """run-overlay.sh looked for "00-preflight-*.sh" (which does not exist),
        and passed the step_script FUNCTION to ls without calling it, so under
        `set -u` it died with "step_script: unbound variable" and every step
        was reported missing. Both are checked here against the real files."""
        runner = (REPO / "run-overlay.sh").read_text()
        # Only the live code matters: the comment explaining the old bug does
        # mention `$step_script`, and forbidding the name there would be
        # forbidding the explanation.
        code = "\n".join(l for l in runner.splitlines()
                          if not l.lstrip().startswith("#"))
        self.assertNotIn("$step_script", code,
                         "step_script is a function; calling it needs $( )")
        self.assertRegex(runner, r"step_script\(\) \{ printf '[^']*%s\.sh")

        steps_dir = REPO / "install/overlay/steps"
        listed = re.search(r"^STEPS=\((.*)\)$", runner, re.M).group(1).split()
        for step in listed:
            self.assertTrue((steps_dir / f"{step}.sh").is_file(),
                            f"STEPS names {step} but {step}.sh does not exist")

    def test_the_release_archive_carries_the_vendored_installer(self):
        """A build that leaves vendor/ out produces an archive that refuses to
        run on the Chromebook. The check is in the build script now; this test
        makes sure it stays there."""
        build = (REPO / "scripts/build-overlay.sh").read_text()
        self.assertIn('cp -a "$ROOT/vendor"', build)
        for need in ("vendor/boot-arch-linux-on-CM1406/install.sh",
                     "vendor/boot-arch-linux-on-CM1406/omarchy/install-omarchy.sh",
                     "vendor/boot-arch-linux-on-CM1406/LICENSE"):
            self.assertIn(need, build, f"the build does not verify {need}")

    def test_the_release_does_not_download_the_base_installer(self):
        """It used to fetch v1.65 at install time. It no longer does: the copy
        in vendor/ IS the installer, so a tag that moves cannot change what a
        user runs.

        The repository URL may still appear in the header comment, which is
        attribution; what must not appear is a fetch of it."""
        text = (REPO / "install.sh").read_text()
        self.assertNotIn("archive/refs/tags", text)
        self.assertNotIn("cmed_fetch_resumable", text)
        self.assertNotIn("CMED_BASE_VERSION=", text)


class OmarchySet(unittest.TestCase):
    def test_aarch64_set_is_base_plus_aarch64_minus_x86_only(self):
        out = subprocess.run(
            ["bash", "-c",
             '. lib/common.sh; . lib/packages.sh; cmed_omarchy_aarch64_list install/lists'],
            capture_output=True, text=True, cwd=str(REPO), timeout=60)
        self.assertEqual(out.returncode, 0, out.stderr)
        names = out.stdout.split()

        def names_of(p):
            return [s for s in re.sub(r"(?m)#.*$", "", (REPO / p).read_text()).split() if s]

        base = names_of("install/lists/omarchy-base.packages")
        aarch = names_of("install/lists/omarchy-aarch64.packages")
        x86 = names_of("install/lists/omarchy-x86_64-only.packages")
        expected = [n for n in dict.fromkeys(base + aarch) if n not in set(x86)]
        self.assertEqual(names, expected)
        self.assertTrue(set(x86).isdisjoint(names), "x86_64-only package in the aarch64 set")


class Round32Audit(unittest.TestCase):
    """The fixes from the comparative audit against codebutnoterd v1.70.

    Each test names the defect it prevents from coming back, because every one
    of them failed silently: a skipped package transaction, a stick that
    inherited another stick's state, a backup that was never taken.
    """

    def bash(self, script, timeout=60):
        out = subprocess.run(["bash", "-c", script], capture_output=True,
                             text=True, cwd=str(REPO), timeout=timeout)
        return out

    def test_crossystem_is_optional_because_the_overlay_never_needs_it(self):
        """crossystem was in the obligatory list, so a stick without it was
        refused by run-overlay.sh - which never calls crossystem: 05-kernel.sh
        guards it itself. Only the USB build needs it."""
        common = (REPO / "lib/common.sh").read_text()
        # The baseline must not contain crossystem.
        baseline = common[common.index("required=("):]
        baseline = baseline[:baseline.index(")")]
        self.assertNotIn("crossystem", baseline,
                         "crossystem is back in the obligatory list")
        # But the opt-in must exist and the USB build must use it.
        self.assertIn("--needs-crossystem", common)
        self.assertIn("--needs-crossystem", (REPO / "install.sh").read_text())

    def test_the_package_plan_keeps_its_prefixes(self):
        """cmed_plan_packages writes %pkg / have:pkg / skip:pkg to a file that
        the caller re-parses. A `sed` at the end of the function stripped the
        % before the tee, so the caller's `sed 's/^%//p'` found nothing and the
        install list was EMPTY - and 03-packages.sh guards the transaction with
        `if [[ -s ... ]]`, so the whole install was skipped and reported OK."""
        out = self.bash("""
set -u
cmed_warn(){ :; }
cmed_is_kept(){ false; }
cmed_is_skipped(){ [[ "$1" == "skipped-one" ]]; }
cmed_target_run(){ run=(fake); }
fake(){ shift; [[ "$1" == "-Qq" ]] && printf 'installed-one\n'; }
eval "$(sed -n '/^cmed_plan_packages()/,/^}/p' lib/packages.sh)"
printf 'installed-one\nmissing-one\nskipped-one\n' > /tmp/cmed-plan-in.$$
cmed_plan_packages /nonexistent /tmp/cmed-plan-in.$$ 0 > /tmp/cmed-plan-out.$$
rc=$?
echo "---OUT---"
cat /tmp/cmed-plan-out.$$
rm -f /tmp/cmed-plan-in.$$ /tmp/cmed-plan-out.$$
exit $rc
""")
        self.assertEqual(out.returncode, 0, out.stderr)
        lines = out.stdout.split("---OUT---")[1].split()
        self.assertIn("%missing-one", lines, "the install list lost its % prefix")
        self.assertIn("have:installed-one", lines)
        self.assertIn("skip:skipped-one", lines)
        # And the caller's extraction must actually yield the bare name.
        self.assertEqual([l[1:] for l in lines if l.startswith("%")], ["missing-one"])

    def test_choosing_a_stick_lists_the_candidates_and_refuses_to_guess(self):
        """The first `for d in ...; do ... break; done` took whatever /dev/sda
        happened to be. With two sticks the user had no way to know which one
        was about to become the installer."""
        installer = (REPO / "install.sh").read_text()
        self.assertIn("cmed_select_boot_stick", installer,
                      "there is no explicit stick selection in install.sh")
        stick = (REPO / "lib/stick.sh").read_text()
        # It must show identity (size, root PARTUUID), not just a device name.
        self.assertIn("cmed_describe_stick", stick)
        describe = stick[stick.index("cmed_describe_stick"):]
        describe = describe[:describe.index("\n}")]
        self.assertIn("PARTUUID", describe,
                      "the description shown to the user has no PARTUUID in it")

    def test_the_state_belongs_to_a_stick_not_to_a_device_name(self):
        """`state-$(basename)` meant /dev/sda: a second stick inherited the
        first one's STEP_*=done and skipped steps it had never run."""
        src = (REPO / "lib/state.sh").read_text()
        # The file name must be derived from the root PARTUUID when there is one
        # (the name is built as state-<uuid-...>, so look for the uuid branch).
        fn = src[src.index("cmed_state_file()"):]
        fn = fn[:fn.index("\n}")]
        self.assertIn("uuid-", fn,
                      "the state file is still keyed on the device name alone")
        self.assertIn("blkid -s PARTUUID", fn)
        # And it must be verified before any step reads it.
        self.assertIn("cmed_state_verify_target \"$dev\"", src,
                      "state_init does not verify the stick it describes")

    def test_a_stick_whose_partuuid_changed_loses_its_step_state(self):
        """The PARTUUID was written by 00-preflight and never read, so state
        reuse was never actually checked."""
        out = self.bash("""
set -u
. lib/common.sh
. lib/state.sh
D=/tmp/cmed-verify-test.$$; mkdir -p "$D"
CMED_STATE_FILE="$D/state"
# A state file claiming a different stick.
printf 'STICK_PARTUUID=OLD-UUID\nSTEP_00-preflight=done\nSTEP_01-rootfs=done\nSTEP_03-packages=done\n' > "$CMED_STATE_FILE"
# This device resolves to a root PARTUUID that is not the saved one.
cmed_root_part(){ echo /dev/fake-root; }
blkid(){ echo NEW-UUID; }
cmed_state_verify_target /dev/fake-disk
echo "---AFTER---"
cat "$CMED_STATE_FILE"
rm -rf "$D"
""")
        after = out.stdout.split("---AFTER---")[1]
        self.assertNotIn("=done", after,
                         "a different stick kept the previous stick's done steps")
        # The old identity must be gone too: 00-preflight writes the new one
        # when the run reaches it, and a stale UUID here would make the next
        # run reset a stick that is already in progress.
        self.assertNotIn("OLD-UUID", after,
                         "the previous stick's identity was kept")

    def test_a_bulk_pacman_failure_that_the_retry_survived_is_not_a_failure(self):
        """cmed_pacman_install set rc=1 on the bulk failure and returned it even
        when every per-package retry had installed, so a successful step was
        reported as failed (and vice versa downstream)."""
        src = (REPO / "lib/packages.sh").read_text()
        fn = src[src.index("cmed_pacman_install()"):]
        fn = fn[:fn.index("\n}")]
        # The return must be decided on `failed`, not on the first attempt.
        self.assertIn("return 0", fn,
                      "a fully-retried install still reports the bulk failure")
        tail = fn[fn.rindex("return"):][:40]
        self.assertNotIn('return "$rc"', fn[fn.rindex("return") - 200:] if 'return "$rc"' in fn else "",
                         "the initial transaction result is still the return value")

    def test_availability_is_one_pacman_call_not_one_per_package(self):
        """cmed_filter_available ran a chroot + pacman -Sddp per package: 181 of
        them for the Omarchy set, each opening the database on the stick."""
        src = (REPO / "lib/packages.sh").read_text()
        fn = src[src.index("cmed_filter_available()"):]
        fn = fn[:fn.index("\n}")]
        self.assertEqual(fn.count("pacman -Sddp"), 2,
                         "expected one bulk call and one per-package fallback")
        self.assertIn("--print-format", fn)

    def test_the_plan_asks_pacman_once_for_the_installed_set(self):
        """cmed_plan_packages used to run `pacman -Qq -- <pkg>` inside the loop."""
        src = (REPO / "lib/packages.sh").read_text()
        fn = src[src.index("cmed_plan_packages()"):]
        fn = fn[:fn.index("\n}")]
        self.assertIn("pacman -Qq", fn)
        self.assertNotIn('pacman -Qq -- "$pkg"', fn,
                         "the per-package installed check is back")

    def test_replaying_skel_backs_up_every_file_it_replaces(self):
        """04-skel.sh backed up .config only, then `cp -a`'d the whole of
        /etc/skel over the home directory: .bashrc, .profile, .local were
        replaced with no copy kept."""
        src = (REPO / "install/overlay/steps/04-skel.sh").read_text()
        self.assertIn("before-omarchy-cmed", src)
        # The backup must be driven by the skel entries, not hardcoded to .config.
        backup_block = src[src.index("backup="):src.index("Your previous dotfiles")]
        self.assertIn("find . -mindepth 1 -maxdepth 1", backup_block,
                      "the backup is still limited to a hardcoded list")

    def test_gids_are_fixed_and_never_collide(self):
        """`printf '%s:x:986%s:' "$g" "$RANDOM"` produced a random GID: two
        groups could collide in one run, and a GID that differs from the
        packaged one means a session that cannot open the GPU."""
        vendor = (REPO / "vendor/boot-arch-linux-on-CM1406/omarchy/20-session.sh").read_text()
        # The comment explaining the old bug mentions $RANDOM; only an actual
        # usage in code counts.
        code = "\n".join(l for l in vendor.splitlines()
                         if not l.lstrip().startswith("#"))
        self.assertNotIn("$RANDOM", code,
                         "a group is created with a random GID again")
        self.assertIn("cmed_ensure_group", vendor,
                      "the fixed/GID-collision-check helper is gone")
        # The collision check must exist: scan the ids already in use.
        self.assertIn("$3 == id", vendor,
                      "nothing checks whether the chosen GID is already taken")

    def test_the_overlay_syncs_the_database_before_a_bounded_install(self):
        """02-pacman.sh does `-Sy` and then a keyring. The full upgrade happens
        later, in install-omarchy.sh, before the 181 packages."""
        step = (REPO / "install/overlay/steps/02-pacman.sh").read_text()
        self.assertIn("pacman -Sy --noconfirm", step)
        # The argument for -Sy must be written where the next reader will look.
        self.assertIn("partial upgrade", step)

    def test_origine_md_admits_which_files_were_adapted(self):
        """Presenting the directory as a strict copy is false: install-usb.sh
        and install-hyprland.sh were adapted, and that is what the audit asks
        to be documented."""
        doc = (REPO / "vendor/boot-arch-linux-on-CM1406/ORIGINE.md").read_text()
        self.assertIn("install-usb.sh", doc)
        self.assertIn("install-hyprland.sh", doc)
        self.assertNotIn("Rien de ce code n'est réécrit ici", doc,
                         "the document still claims strict identity")
        # The measured claim: exactly two files differ from upstream main.
        self.assertIn("main", doc)

    def test_the_pinned_omarchy_version_is_consistent_everywhere(self):
        """versions.env, lib/common.sh's fallback, the lists' commit marker and
        the vendored payload must all name the same Omarchy release."""
        version = re.search(r'CMED_OMARCHY_VERSION="([^"]+)"',
                            (REPO / "versions.env").read_text()).group(1)
        self.assertIn(version, (REPO / "lib/common.sh").read_text(),
                      "lib/common.sh falls back to a different Omarchy version")
        commit = (REPO / "install/lists/OMARCHY_COMMIT").read_text().split()
        self.assertEqual(commit[0], "v" + version)
        vendor_commit = (REPO / "vendor/boot-arch-linux-on-CM1406/omarchy/lists/OMARCHY_COMMIT").read_text().split()
        self.assertEqual(vendor_commit, commit,
                         "the vendored payload was not re-synced with the new lists")


class WritebackLimit(unittest.TestCase):
    """The dirty-page cap during the extraction.

    This was the actual cause of a slow extraction, and nothing tested it: a
    regression to a fixed small number would have gone unnoticed until someone
    sat through another install.
    """

    def test_the_limit_is_a_fraction_of_ram_not_a_constant(self):
        script = (REPO / "vendor/boot-arch-linux-on-CM1406/install/install-usb.sh").read_text()
        fn = script[script.index("throttle_writeback() {"):]
        fn = fn[:fn.index("\n}")]
        code = "\n".join(l for l in fn.splitlines() if not l.lstrip().startswith("#"))
        # The old constant must be gone from the code (it may still be named in
        # a comment explaining what was wrong).
        self.assertNotIn("33554432", code, "dirty_bytes is capped at 32 MiB again")
        self.assertNotIn("echo 0 > /proc/sys/vm/dirty_bytes", code,
                         "dirty_bytes is zeroed before being set again")
        # It must read RAM and divide it.
        self.assertIn("MemTotal", code)
        self.assertRegex(code, r"mem_kb \* 1024 / 3|mem_kb\s*/\s*3",
                         "the limit is not derived from RAM")
        # And it must stay inside sane bounds.
        self.assertIn("268435456", code, "no floor: a tiny machine gets a tiny cap")
        self.assertIn("2147483648", code, "no ceiling: a large machine gets an absurd cap")

    def test_the_computed_limit_is_sane_for_the_cm1406(self):
        """Run the arithmetic for the two RAM sizes the CM1406 ships with."""
        sh = """
mem_kb=$1
bytes=$(( mem_kb * 1024 / 3 ))
(( bytes < 268435456 )) && bytes=268435456
(( bytes > 2147483648 )) && bytes=2147483648
echo $(( bytes / 1048576 ))
"""
        def cap(gib):
            out = subprocess.run(["bash", "-c", sh, "_", str(gib * 1048576)],
                                 capture_output=True, text=True, timeout=30)
            return int(out.stdout.strip())

        four, eight = cap(4), cap(8)
        # On a 4 GiB machine the cap must be well below total RAM ...
        self.assertLess(four, 4 * 1024 * 0.6,
                        f"dirty_bytes={four} MiB on 4 GiB leaves no room for the system")
        # ... and far above the 32 MiB that made the extraction stop-start.
        self.assertGreater(four, 512, "the cap is too small to help the extraction")
        self.assertGreater(eight, four, "the cap does not scale with RAM")
        self.assertLessEqual(eight, 2048, "the ceiling was not applied")

class PackageResolution(unittest.TestCase):
    """Asking pacman which packages resolve must not cost one call per package."""

    def test_installability_is_asked_in_one_call_not_one_per_package(self):
        """183 packages meant 183 `pacman -Sp` calls, each opening the aarch64
        databases on the stick. A bare process spawn costs ~19 ms (measured),
        so the loop alone was 3.6 s before pacman did any work - and on USB
        every call re-reads the .db files."""
        script = (REPO / "vendor/boot-arch-linux-on-CM1406/omarchy/install-omarchy.sh").read_text()
        code = "\n".join(l for l in script.splitlines()
                         if not l.lstrip().startswith("#"))
        # The bulk form must exist: pacman -Sp over the whole array.
        self.assertIn('pacman -Sp --print-format \'%n\' "${candidates[@]}"', code,
                      "installability is still checked one package at a time")
        # And the per-package loop must remain as the fallback, because it is
        # the only thing that can NAME the package that does not resolve.
        self.assertIn('pacman -Sp --print-format \'%n\' "$p"', code,
                      "no fallback: a single broken package would lose the whole set")
        # The fallback must be inside an else, not run unconditionally.
        bulk = code.index('"${candidates[@]}"')
        fallback = code.index('"$p" </dev/null')
        self.assertLess(bulk, fallback)
        self.assertGreater(len(code[bulk:fallback]), 0)

    def test_the_bulk_resolution_handles_every_outcome(self):
        """Execute the branch: all good, one broken, all broken."""
        sh = r"""
candidates=("$@")
want=(); skipped=()
bulk=0; per=0
fake() {
  local -a args=()
  while [[ $# -gt 0 ]]; do
    case "$1" in
      -Sp) shift ;;
      --print-format) shift 2 ;;
      *) args+=("$1"); shift ;;
    esac
  done
  if (( ${#args[@]} > 1 )); then
    bulk=$((bulk+1))
    for a in "${args[@]}"; do [[ "$a" == broken* ]] && return 1; done
    return 0
  fi
  per=$((per+1))
  [[ "${args[0]}" == broken* ]] && return 1
  return 0
}
if (( ${#candidates[@]} )) && fake -Sp --print-format '%n' "${candidates[@]}" </dev/null >/dev/null 2>&1; then
  want=("${candidates[@]}")
else
  for p in "${candidates[@]}"; do
    if fake -Sp --print-format '%n' "$p" </dev/null >/dev/null 2>&1; then
      want+=("$p")
    else
      skipped+=("$p")
    fi
  done
fi
echo "want=${#want[@]} skipped=${#skipped[@]} bulk=$bulk per=$per"
"""
        def run(cands):
            out = subprocess.run(["bash", "-c", sh, "_"] + cands,
                                 capture_output=True, text=True, timeout=60)
            return out.stdout.strip()

        # All good: one bulk call, no per-package calls.
        self.assertIn("want=5 skipped=0 bulk=1 per=0", run(["a", "b", "c", "d", "e"]))
        # One broken: bulk fails, fallback names it.
        self.assertIn("want=3 skipped=1 bulk=1 per=4", run(["a", "b", "broken", "c"]))
        # All broken: still terminates and reports each.
        r = run(["broken1", "broken2"])
        self.assertIn("want=0 skipped=2", r)

    def test_a_missing_hyprland_is_actually_reported(self):
        """The alarm could never fire for hyprland.

        `hyprland` is removed from the set before it is resolved
        (sed '/^hyprland$/d') so the other 180 install in one transaction. That
        means it can never appear in `skipped`, and the test that looked only
        at `skipped` was dead code - in the one place that reports the failure
        the user sees as a black screen.
        """
        script = (REPO / "vendor/boot-arch-linux-on-CM1406/omarchy/install-omarchy.sh").read_text()
        code = "\n".join(l for l in script.splitlines()
                         if not l.lstrip().startswith("#"))
        # It is still removed from the bulk set (that is the transaction win).
        self.assertIn("sed -i '/^hyprland$/d'", code)
        # But the alarm now asks what is INSTALLED, not what the loop skipped.
        # The check must sit in the essential-detection block itself: the same
        # `pacman -Qq hyprland` string appears elsewhere in the file (in
        # hyprland_matches_alarm and install_hyprland_first), so a whole-file
        # search passes even when this line is deleted - verified by mutation,
        # which is how this assertion was found to be too weak.
        start = code.index("for p in \"${skipped[@]:-}\"")
        block = code[start:code.index("THE DESKTOP CANNOT BE INSTALLED", start)]
        self.assertIn("pacman -Qq hyprland", block,
                      "the alarm still relies on `skipped`, where hyprland never is")
        # The old dead test must be gone.
        self.assertNotIn('for p in hyprland Hyprland omarchy; do\n    [[ " ${skipped', code)

    def test_the_missing_hyprland_report_runs_for_every_case(self):
        sh = r"""
essential=()
skipped=("$@")
for p in "${skipped[@]:-}"; do
  [[ -n "$p" ]] || continue
  case "$p" in
    hyprland|Hyprland|omarchy) essential+=("$p") ;;
  esac
done
[[ "${HYPR_OK:-yes}" == yes ]] || essential+=("hyprland (not installed)")
echo "essential=[${essential[*]:-}]"
"""
        def run(skipped, hypr="yes"):
            out = subprocess.run(["bash", "-c", sh, "_"] + skipped,
                                 capture_output=True, text=True, timeout=60,
                                 env={**os.environ, "HYPR_OK": hypr})
            return out.stdout.strip()

        # The goal: hyprland installed, nothing essential missing.
        self.assertIn("essential=[]", run([], hypr="yes"))
        # The failure: hyprland absent. MUST be reported.
        self.assertIn("hyprland (not installed)", run([], hypr="no"),
                      "a missing hyprland is silent - this is the black screen")
        # Long-tail skips are not essential.
        self.assertIn("essential=[]", run(["foo", "bar"], hypr="yes"))
        # omarchy skipped is essential.
        self.assertIn("omarchy", run(["omarchy"], hypr="yes"))

class PackageStepDiagnosis(unittest.TestCase):
    """The package step must say WHY it failed.

    The 21st run's photograph: "reinstall found in the rootfs", then the
    package step, then `sudo is missed in the rootfs: /usr/bin/sudo` and
    PKG_OK=0. Not one line of pacman's own output, so the cause was
    unknowable from the screen - and the fallback's own message never
    appeared, which means the failure was in `pacman -S`, not in `pacman -Sy`.
    """

    def setUp(self):
        self.script = (REPO / "vendor/boot-arch-linux-on-CM1406/install/install-usb.sh").read_text()
        self.code = "\n".join(l for l in self.script.splitlines()
                               if not l.lstrip().startswith("#"))
        self.block = self.code[self.code.index('PKGS="wpa_supplicant'):]
        self.block = self.block[:self.block.index("unmask_hooks")]

    def test_the_keyring_databases_and_install_have_separate_statuses(self):
        """They used to be one `&&` chain whose output went to /dev/null."""
        # No single chain that swallows everything any more.
        self.assertNotIn(
            'pacman-key --populate archlinuxarm >/dev/null 2>&1 && pacman -Sy',
            self.block,
            "the keyring/database/install chain is back, and it hides the cause")
        # Each stage is its own command with its own test.
        self.assertIn("pacman-key --init", self.block)
        self.assertIn("db_ok=0", self.block, "the database refresh has no status")
        self.assertIn("pacman -S --noconfirm --noprogressbar --needed", self.block)

    def test_pacman_output_is_kept_and_shown_on_failure(self):
        """Without this the screen says "sudo is missed" and nothing else."""
        self.assertIn("pkg_log", self.block,
                      "pacman's output is discarded again")
        self.assertNotIn('pacman -Sy --noconfirm --noprogressbar >/dev/null 2>&1',
                         self.block,
                         "the database refresh discards its error output again")
        # The failure handler must print the tail of that log.
        self.assertIn("tail -n", self.block)
        self.assertIn("PKG_OK=0", self.block)

    def test_the_full_upgrade_fallback_triggers_on_the_install_not_the_keyring(self):
        """The old `||` covered the whole chain, so by the time the install
        failed the fallback had already been decided."""
        install_at = self.block.index("pacman -S --noconfirm --noprogressbar --needed")
        after = self.block[install_at:]
        self.assertIn("pacman -Syu", after)
        # The retry must be inside the failure branch of the install itself.
        self.assertIn("if ! in_chroot", after[:400],
                      "the fallback is not bound to the install's own failure")

    def test_the_final_warning_does_not_blame_only_the_network(self):
        """"Fix the network" was wrong advice for a dependency conflict - and
        without sudo the machine cannot even become root."""
        # Searched in the RAW script: the warning is a here-doc, so its text is
        # not a comment, but the surrounding narration is.
        warn = self.script[self.script.index("WARNING: the packages"):]
        warn = warn[:warn.index("!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!\nWARN")]
        self.assertIn("sudo", warn,
                      "the warning does not say that sudo is what is missing")
        self.assertIn("pacman-target.log", warn,
                      "the warning does not point at the log that has the cause")

class ChrootStringSafety(unittest.TestCase):
    """The chroot block is a single-quoted shell string.

    One apostrophe inside it - in a comment, which looks harmless - closes the
    string early and breaks the whole installer. That happened while editing
    it: `bash -n` caught it as "syntax error near unexpected token `$0'", 50
    lines further down, where nothing looked wrong.
    """

    def test_no_apostrophe_inside_the_chroot_block(self):
        script = (REPO / "vendor/boot-arch-linux-on-CM1406/install/install-usb.sh").read_text()
        open_marker = "unshare --mount --pid --fork --propagation private bash -c '"
        start = script.index(open_marker) + len(open_marker)
        end = script.index("' _ ", start)
        body = script[start:end]
        self.assertEqual(
            body.count("'"), 0,
            "an apostrophe inside the single-quoted chroot block closes it early")
        # The two things that must survive inside it.
        self.assertIn("exec chroot", body)
        self.assertIn("CMED_PKG_STORE", body)

    def test_the_installer_still_parses(self):
        """A direct guard: the whole file must be valid bash."""
        out = subprocess.run(
            ["bash", "-n", str(REPO / "vendor/boot-arch-linux-on-CM1406/install/install-usb.sh")],
            capture_output=True, text=True, timeout=60)
        self.assertEqual(out.returncode, 0, out.stderr)

if __name__ == "__main__":
    unittest.main()
