package webhook

import (
	"context"
	"fmt"
	"os"
	"path/filepath"

	kubesolokubernetes "github.com/portainer/kubesolo/internal/kubernetes"
	"github.com/portainer/kubesolo/types"
	"github.com/rs/zerolog/log"
	admissionregistrationv1 "k8s.io/api/admissionregistration/v1"
	k8serrors "k8s.io/apimachinery/pkg/api/errors"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
)

// createConfiguration creates the webhook configuration
func (w *Service) createConfiguration() (*admissionregistrationv1.MutatingWebhookConfiguration, error) {
	caCert, err := os.ReadFile(filepath.Join(w.pkiPath, "webhook", "webhook.crt"))
	if err != nil {
		return nil, fmt.Errorf("failed to read CA certificate: %v", err)
	}

	failurePolicy := admissionregistrationv1.Ignore
	// NoneOnDryRun, not None: the Service path patches status out of band, which
	// is a real side effect for normal requests. processServiceMutation
	// suppresses it for dry-run requests, which is exactly what this declares.
	sideEffects := admissionregistrationv1.SideEffectClassNoneOnDryRun
	timeoutSeconds := int32(30)

	// Pods and PVCs are Create-only on purpose: pod spec.nodeName is immutable
	// after creation, so returning that patch on an update would make the
	// apiserver reject the request.
	//
	// Jobs are not matched: their pods get spec.nodeName like any other pod, and
	// a controller that compares a Job with the one it made, such as
	// helm-controller, suspends a Job that was changed.
	rules := []admissionregistrationv1.RuleWithOperations{
		{
			Operations: []admissionregistrationv1.OperationType{
				admissionregistrationv1.Create,
			},
			Rule: admissionregistrationv1.Rule{
				APIGroups:   []string{"", "apps"},
				APIVersions: []string{"v1"},
				Resources:   []string{"pods", "persistentvolumeclaims"},
			},
		},
	}

	if w.loadBalancer {
		// Services additionally match Update so an existing Service changed to
		// type LoadBalancer still gets its EXTERNAL-IP set. Only the main
		// resource is matched, not services/status, so the status patch this
		// triggers does not re-enter the webhook.
		rules = append(rules, admissionregistrationv1.RuleWithOperations{
			Operations: []admissionregistrationv1.OperationType{
				admissionregistrationv1.Create,
				admissionregistrationv1.Update,
			},
			Rule: admissionregistrationv1.Rule{
				APIGroups:   []string{""},
				APIVersions: []string{"v1"},
				Resources:   []string{"services"},
			},
		})
	}

	return &admissionregistrationv1.MutatingWebhookConfiguration{
		ObjectMeta: metav1.ObjectMeta{
			Name: types.DefaultWebhookName,
		},
		Webhooks: []admissionregistrationv1.MutatingWebhook{
			{
				Name: types.DefaultWebhookName,
				ClientConfig: admissionregistrationv1.WebhookClientConfig{
					URL:      kubesolokubernetes.StringPtr("https://" + w.address() + "/mutate"),
					CABundle: caCert,
				},
				Rules:                   rules,
				FailurePolicy:           &failurePolicy,
				SideEffects:             &sideEffects,
				TimeoutSeconds:          &timeoutSeconds,
				AdmissionReviewVersions: []string{"v1"},
				NamespaceSelector:       nil,
				ReinvocationPolicy:      (*admissionregistrationv1.ReinvocationPolicyType)(kubesolokubernetes.StringPtr("IfNeeded")),
			},
		},
	}, nil
}

// createOrUpdateConfig creates or updates the webhook configuration
func (w *Service) createOrUpdateConfig(webhookConfig *admissionregistrationv1.MutatingWebhookConfiguration) error {
	cs := w.getClientset()
	existingConfig, err := cs.AdmissionregistrationV1().MutatingWebhookConfigurations().Get(context.Background(), types.DefaultWebhookName, metav1.GetOptions{})
	if err != nil {
		if k8serrors.IsNotFound(err) {
			return w.createConfig(webhookConfig)
		}
		return fmt.Errorf("failed to get existing webhook configuration: %v", err)
	}

	return w.updateConfig(webhookConfig, existingConfig)
}

// createConfig creates a new webhook configuration
func (w *Service) createConfig(webhookConfig *admissionregistrationv1.MutatingWebhookConfiguration) error {
	cs := w.getClientset()
	_, err := cs.AdmissionregistrationV1().MutatingWebhookConfigurations().Create(context.Background(), webhookConfig, metav1.CreateOptions{})
	if err != nil {
		return fmt.Errorf("failed to create webhook configuration: %v", err)
	}

	log.Info().Str("component", "webhook").Msg("created webhook configuration")
	return nil
}

// updateConfig updates an existing webhook configuration
func (w *Service) updateConfig(webhookConfig *admissionregistrationv1.MutatingWebhookConfiguration, existingConfig *admissionregistrationv1.MutatingWebhookConfiguration) error {
	webhookConfig.ResourceVersion = existingConfig.ResourceVersion
	cs := w.getClientset()
	_, err := cs.AdmissionregistrationV1().MutatingWebhookConfigurations().Update(context.Background(), webhookConfig, metav1.UpdateOptions{})
	if err != nil {
		return fmt.Errorf("failed to update webhook configuration: %v", err)
	}

	log.Info().Str("component", "webhook").Msg("updated webhook configuration")
	return nil
}
