package cli

import (
	"fmt"
	"path/filepath"
	"runtime"

	"github.com/portainer/kubesolo/internal/cli/config"
	"github.com/portainer/kubesolo/internal/cli/detect"
	"github.com/portainer/kubesolo/internal/cli/download"
	"github.com/portainer/kubesolo/internal/cli/ui"
	"github.com/spf13/cobra"
)

func downloadCmd(cfg *config.Config) *cobra.Command {
	var dir string
	var targetArch string
	var variant string

	cmd := &cobra.Command{
		Use:   "download",
		Short: "Download the KubeSolo binary bundle for offline installation",
		Long: `Download the KubeSolo release tarball and kubesoloctl binary to a local
directory for use on air-gapped machines.

By default the bundle targets the current host's architecture. Use --arch to
prepare a bundle for a different target, e.g. when downloading on an amd64
laptop for deployment to an arm64 device.

The bundle holds the offline build, which embeds every image it starts, so it
runs without a registry. Use --variant=online for the smaller online build,
which pulls those images at every start.

Examples:
  kubesoloctl download --version=v1.3.1 --path=./offline-bundle
  kubesoloctl download --version=v1.3.1 --path=./offline-bundle --arch=arm64
  kubesoloctl download --version=v1.3.1 --path=./offline-bundle --arch=amd64-musl`,
		RunE: func(cmd *cobra.Command, args []string) error {
			p := ui.New()
			p.Header("download")

			if dir == "" {
				dir = "."
			}
			if err := checkVariant(variant); err != nil {
				return p.Fail("variant", err)
			}
			// KubeSolo has no macOS binaries — the target arch must be specified
			// explicitly when downloading from a Mac for deployment to a Linux device.
			if targetArch == "" && runtime.GOOS == "darwin" {
				return fmt.Errorf("on macOS, KubeSolo has no native binaries — specify the target Linux arch with --arch (e.g. --arch=amd64 or --arch=arm64)")
			}

			p.Step("Resolving target architecture")
			var info *detect.SystemInfo
			var err error
			if targetArch != "" {
				info, err = detect.ForTarget(targetArch)
			} else {
				info, err = detect.Detect()
			}
			if err != nil {
				return p.Fail("architecture detection", err)
			}
			archiveName := info.ArchiveName(cfg.Version, variant)
			p.OK("Target resolved", archiveName)

			newerReleaseNotice(p, cmd, cfg.Version)
			p.Step(fmt.Sprintf("Downloading KubeSolo %s", cfg.Version))
			sameArch := targetArch == "" || info.Arch == runtime.GOARCH && runtime.GOOS == "linux"
			if err := download.DownloadBundle(dir, archiveName, info.InstallerName(), cfg.Version, sameArch); err != nil {
				return p.Fail("download", err)
			}

			p.Done(fmt.Sprintf("Bundle ready in %s", dir))
			p.Section("Next steps")
			p.Info("Transfer the files to the target machine, then:")
			p.Info(fmt.Sprintf("  sudo ./kubesoloctl install --offline-install=%s", filepath.Join(dir, archiveName)))
			return nil
		},
	}

	cmd.Flags().StringVar(&cfg.Version, "version",
		envOr("KUBESOLO_VERSION", config.DefaultVersion),
		"Version to download")
	cmd.Flags().StringVar(&dir, "path", ".", "Directory to download files into")
	cmd.Flags().StringVar(&variant, "variant", detect.VariantOffline,
		"Release build to download: offline, with every image embedded, or online")
	cmd.Flags().StringVar(&targetArch, "arch", "",
		"Target architecture for the bundle (default: current host).\n"+
			"Valid values: amd64, arm64, arm, riscv64, and each with a -musl suffix.\n"+
			"The -musl suffix selects the musl KubeSolo archive; the kubesoloctl binary has no libc split.")
	return cmd
}
