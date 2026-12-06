package cli

import (
	"context"
	"fmt"
	"os"

	"github.com/portainer/kubesolo/internal/cli/detect"
	"github.com/portainer/kubesolo/internal/cli/ui"
	"github.com/portainer/kubesolo/internal/upgrade"
)

// variantFlagUsage is the help text of --variant on install and upgrade.
const variantFlagUsage = "Release build to download: online, or offline with every image embedded for air-gapped hosts (default: the build that is installed, or online)"

// checkVariant returns an error for a --variant other than online or offline.
func checkVariant(variant string) error {
	switch variant {
	case "", detect.VariantOnline, detect.VariantOffline:
		return nil
	}
	return fmt.Errorf("--variant %q must be %q or %q", variant, detect.VariantOnline, detect.VariantOffline)
}

// buildVariant returns the release build to download: the one asked for, else
// the one of the binary installed at binary, so that reinstalling or upgrading
// the offline build of an air-gapped node does not replace it with the online
// build, which pulls images at every start. A new host gets the online build.
func buildVariant(p *ui.Printer, asked, binary, dataDir string) string {
	if asked != "" {
		return asked
	}
	if _, err := os.Stat(binary); err != nil {
		return detect.VariantOnline
	}
	v, reported := upgrade.InstalledVariant(context.Background(), binary, dataDir)
	if reported {
		p.Info(fmt.Sprintf("keeping the %s build that is installed", v))
	} else {
		p.Info(fmt.Sprintf("keeping the %s build that is installed, judged by the images in %s; choose one with --variant", v, dataDir))
	}
	return v
}
