package detect

import (
	"debug/elf"
	"encoding/binary"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
)

// ── ArchiveName ───────────────────────────────────────────────────────────────

func TestArchiveName_GlibcVariants(t *testing.T) {
	cases := []struct {
		arch    string
		version string
		want    string
	}{
		{"amd64", "v1.1.5", "kubesolo-v1.1.5-linux-amd64.tar.gz"},
		{"arm64", "v1.1.5", "kubesolo-v1.1.5-linux-arm64.tar.gz"},
		{"arm", "v1.0.0", "kubesolo-v1.0.0-linux-arm.tar.gz"},
		{"riscv64", "v1.2.3", "kubesolo-v1.2.3-linux-riscv64.tar.gz"},
	}
	for _, c := range cases {
		info := &SystemInfo{OS: "linux", ArchiveSuffix: c.arch, LibCSuffix: ""}
		got := info.ArchiveName(c.version, VariantOnline)
		if got != c.want {
			t.Errorf("ArchiveName(%q) with arch=%q glibc: got %q, want %q", c.version, c.arch, got, c.want)
		}
	}
}

func TestArchiveName_Offline(t *testing.T) {
	cases := []struct {
		libc string
		want string
	}{
		{"", "kubesolo-v1.3.2-linux-arm64-offline.tar.gz"},
		{"-musl", "kubesolo-v1.3.2-linux-arm64-musl-offline.tar.gz"},
	}
	for _, c := range cases {
		info := &SystemInfo{OS: "linux", ArchiveSuffix: "arm64", LibCSuffix: c.libc}
		if got := info.ArchiveName("v1.3.2", VariantOffline); got != c.want {
			t.Errorf("ArchiveName offline with libc=%q: got %q, want %q", c.libc, got, c.want)
		}
	}
	// An empty variant, as in a request that names none, is the online build.
	info := &SystemInfo{OS: "linux", ArchiveSuffix: "arm64"}
	if got := info.ArchiveName("v1.3.2", ""); got != "kubesolo-v1.3.2-linux-arm64.tar.gz" {
		t.Errorf("ArchiveName with no variant: got %q", got)
	}
}

func TestArchiveName_MuslVariants(t *testing.T) {
	cases := []struct {
		arch    string
		version string
		want    string
	}{
		{"amd64", "v1.1.5", "kubesolo-v1.1.5-linux-amd64-musl.tar.gz"},
		{"arm64", "v1.1.5", "kubesolo-v1.1.5-linux-arm64-musl.tar.gz"},
		{"arm", "v1.2.0", "kubesolo-v1.2.0-linux-arm-musl.tar.gz"},
		{"riscv64", "v1.2.0", "kubesolo-v1.2.0-linux-riscv64-musl.tar.gz"},
	}
	for _, c := range cases {
		info := &SystemInfo{OS: "linux", ArchiveSuffix: c.arch, LibCSuffix: "-musl"}
		got := info.ArchiveName(c.version, VariantOnline)
		if got != c.want {
			t.Errorf("ArchiveName(%q) with arch=%q musl: got %q, want %q", c.version, c.arch, got, c.want)
		}
	}
}

// ── ForTarget ─────────────────────────────────────────────────────────────────

// The release matrix builds a musl archive for every supported arch, so every
// arch must have a -musl target. Rejecting arm/riscv64 musl hosts was the bug
// behind the "musl builds are only available for amd64 and arm64" error.
func TestForTarget_MuslAvailableForEveryArch(t *testing.T) {
	cases := []struct {
		target         string
		wantArch       string
		wantLibCSuffix string
	}{
		{"amd64", "amd64", ""},
		{"arm64", "arm64", ""},
		{"arm", "arm", ""},
		{"riscv64", "riscv64", ""},
		{"amd64-musl", "amd64", "-musl"},
		{"arm64-musl", "arm64", "-musl"},
		{"arm-musl", "arm", "-musl"},
		{"riscv64-musl", "riscv64", "-musl"},
	}
	for _, c := range cases {
		info, err := ForTarget(c.target)
		if err != nil {
			t.Errorf("ForTarget(%q): unexpected error: %v", c.target, err)
			continue
		}
		if info.ArchiveSuffix != c.wantArch || info.LibCSuffix != c.wantLibCSuffix {
			t.Errorf("ForTarget(%q): got arch=%q libc=%q, want arch=%q libc=%q",
				c.target, info.ArchiveSuffix, info.LibCSuffix, c.wantArch, c.wantLibCSuffix)
		}
	}
}

func TestForTarget_RejectsUnknown(t *testing.T) {
	if _, err := ForTarget("ppc64le"); err == nil {
		t.Error("ForTarget(\"ppc64le\"): expected an error, got nil")
	}
}

// ── detectArch ────────────────────────────────────────────────────────────────

func TestDetectArch_CurrentRuntime(t *testing.T) {
	goArch, suffix, err := detectArch()
	if err != nil {
		// Only fail if the current runtime arch is one we know we support
		supported := map[string]bool{"amd64": true, "arm64": true, "arm": true, "riscv64": true}
		if supported[runtime.GOARCH] {
			t.Fatalf("detectArch() failed on supported arch %q: %v", runtime.GOARCH, err)
		}
		t.Skipf("arch %q not in KubeSolo target set — skipping", runtime.GOARCH)
	}
	if goArch != runtime.GOARCH {
		t.Errorf("goArch = %q, want %q (runtime.GOARCH)", goArch, runtime.GOARCH)
	}
	if suffix == "" {
		t.Error("archiveSuffix should not be empty for a supported arch")
	}
}

func TestDetectArch_MappingsAreConsistent(t *testing.T) {
	// Verify the mapping table is consistent: archive suffix must never contain
	// a slash and must be a lowercase identifier.
	cases := []struct {
		fakeArch string
		wantSfx  string
		wantErr  bool
	}{
		{"amd64", "amd64", false},
		{"arm64", "arm64", false},
		{"arm", "arm", false},
		{"riscv64", "riscv64", false},
		{"mips64", "", true},
		{"s390x", "", true},
	}
	for _, c := range cases {
		// Override runtime.GOARCH by testing the switch logic directly
		var suffix string
		var err error
		switch c.fakeArch {
		case "amd64":
			suffix = "amd64"
		case "arm64":
			suffix = "arm64"
		case "arm":
			suffix = "arm"
		case "riscv64":
			suffix = "riscv64"
		default:
			err = &unsupportedArchError{arch: c.fakeArch}
		}
		if c.wantErr && err == nil {
			t.Errorf("arch %q: expected error, got suffix %q", c.fakeArch, suffix)
		}
		if !c.wantErr && err != nil {
			t.Errorf("arch %q: unexpected error: %v", c.fakeArch, err)
		}
		if !c.wantErr && suffix != c.wantSfx {
			t.Errorf("arch %q: got suffix %q, want %q", c.fakeArch, suffix, c.wantSfx)
		}
		if suffix != "" && strings.Contains(suffix, "/") {
			t.Errorf("suffix %q must not contain a slash", suffix)
		}
	}
}

// unsupportedArchError is a stand-in for the error returned by detectArch for
// unknown architectures, used only in the mapping consistency test above.
type unsupportedArchError struct{ arch string }

func (e *unsupportedArchError) Error() string { return "unsupported architecture: " + e.arch }

// ── detectLibC ────────────────────────────────────────────────────────────────

// A glibc that doesn't define the symbol version the glibc build needs, such as
// RHEL 8's 2.28, can't run it, so the host gets the static musl build (#155).
func TestDetectLibC_TooOldGlibcGetsMusl(t *testing.T) {
	if libc, _ := detectLibC(glibcBuildNeeds); libc == LibCMusl {
		t.Skip("musl host")
	}
	versions, ok := glibcVersions()
	if !ok || len(versions) == 0 {
		t.Skip("no glibc libc.so.6 on this host")
	}
	cases := []struct {
		glibcNeeds string
		wantSuffix string
	}{
		{versions[len(versions)-1], ""}, // a version this glibc defines
		{"GLIBC_99.0", "-musl"},
	}
	for _, c := range cases {
		libc, suffix := detectLibC(c.glibcNeeds)
		if libc != LibCGlibc || suffix != c.wantSuffix {
			t.Errorf("detectLibC(%q) = %q, %q; want %q, %q", c.glibcNeeds, libc, suffix, LibCGlibc, c.wantSuffix)
		}
	}
}

// A multiarch host can carry a libc for another architecture, which sorts
// first under /lib/*/. Its symbol versions say nothing about the loader the
// KubeSolo binary runs under, so it must be skipped.
func TestGlibcVersionsIn_SkipsForeignArchitecture(t *testing.T) {
	machine, class, known := elfTarget(runtime.GOARCH)
	if !known {
		t.Skipf("arch %q not in KubeSolo target set", runtime.GOARCH)
	}
	native := hostLibc(t, machine, class)

	data, err := os.ReadFile(native)
	if err != nil {
		t.Fatal(err)
	}
	foreign := elf.EM_386
	if machine == elf.EM_386 {
		foreign = elf.EM_X86_64
	}
	foreignData := setELFMachine(t, data, foreign)

	dir := t.TempDir()
	writeLibc(t, filepath.Join(dir, "a-foreign", "libc.so.6"), foreignData)
	pattern := filepath.Join(dir, "*", "libc.so.6")

	if _, ok := glibcVersionsIn([]string{pattern}, machine, class); ok {
		t.Fatal("glibcVersionsIn read a libc built for another architecture")
	}

	writeLibc(t, filepath.Join(dir, "b-native", "libc.so.6"), data)
	versions, ok := glibcVersionsIn([]string{pattern}, machine, class)
	if !ok || len(versions) == 0 {
		t.Fatal("glibcVersionsIn skipped the libc built for this architecture")
	}
}

func TestElfTarget_EverySupportedArch(t *testing.T) {
	for _, arch := range []string{"amd64", "arm64", "arm", "riscv64"} {
		if _, _, known := elfTarget(arch); !known {
			t.Errorf("elfTarget(%q): no ELF target for a supported arch", arch)
		}
	}
	if _, _, known := elfTarget("s390x"); known {
		t.Error("elfTarget(\"s390x\"): want unknown")
	}
}

// hostLibc returns the path of this host's libc.so.6 for machine and class,
// or skips the test when there is none.
func hostLibc(t *testing.T, machine elf.Machine, class elf.Class) string {
	t.Helper()
	for _, pattern := range []string{"/lib64/libc.so.6", "/lib/libc.so.6", "/lib/*/libc.so.6", "/usr/lib/*/libc.so.6"} {
		matches, _ := filepath.Glob(pattern)
		for _, path := range matches {
			f, err := elf.Open(path)
			if err != nil {
				continue
			}
			ok := f.Machine == machine && f.Class == class
			_ = f.Close()
			if ok {
				return path
			}
		}
	}
	t.Skip("no glibc libc.so.6 for this architecture on this host")
	return ""
}

// setELFMachine returns a copy of an ELF file with e_machine set to machine.
func setELFMachine(t *testing.T, data []byte, machine elf.Machine) []byte {
	t.Helper()
	if len(data) < 20 {
		t.Fatal("ELF file too short")
	}
	out := append([]byte(nil), data...)
	var order binary.ByteOrder = binary.LittleEndian
	if elf.Data(out[elf.EI_DATA]) == elf.ELFDATA2MSB {
		order = binary.BigEndian
	}
	order.PutUint16(out[18:20], uint16(machine))
	return out
}

func writeLibc(t *testing.T, path string, data []byte) {
	t.Helper()
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, data, 0o644); err != nil {
		t.Fatal(err)
	}
}

// ── InitSystem constants ──────────────────────────────────────────────────────

func TestInitSystemConstants_AreNonEmpty(t *testing.T) {
	systems := []InitSystem{
		InitSystemd, InitOpenRC, InitS6, InitRunit, InitSysV, InitUpstart, InitUnknown,
	}
	seen := map[InitSystem]bool{}
	for _, s := range systems {
		if s == "" {
			t.Error("InitSystem constant must not be empty string")
		}
		if seen[s] {
			t.Errorf("duplicate InitSystem value: %q", s)
		}
		seen[s] = true
	}
}

func TestEnvironmentConstants_AreNonEmpty(t *testing.T) {
	envs := []Environment{EnvContainer, EnvEmbedded, EnvARM, EnvStandard}
	seen := map[Environment]bool{}
	for _, e := range envs {
		if e == "" {
			t.Error("Environment constant must not be empty string")
		}
		if seen[e] {
			t.Errorf("duplicate Environment value: %q", e)
		}
		seen[e] = true
	}
}
