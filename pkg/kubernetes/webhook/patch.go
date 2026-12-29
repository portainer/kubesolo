package webhook

import (
	"github.com/rs/zerolog/log"
	corev1 "k8s.io/api/core/v1"
)

// createNodeNamePatch creates a patch to set the node name for the pod
func (w *Service) createNodeNamePatch(pod corev1.Pod) []map[string]any {
	log.Info().Str("component", "webhook").
		Str("pod", pod.Name).
		Str("namespace", pod.Namespace).
		Str("node", w.nodeName).
		Msg("setting node name for pod")

	return w.nodeNamePatchObj
}
