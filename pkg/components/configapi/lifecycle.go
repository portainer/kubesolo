package configapi

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"os"
	"time"

	"github.com/portainer/kubesolo/internal/config"
	"github.com/portainer/kubesolo/internal/upgrade"
	"github.com/portainer/kubesolo/types"
)

// Lifecycle is what the upgrade, rollback, restart and status endpoints need
// from the running KubeSolo. The functions are fields so tests can replace
// them; main supplies the real ones.
type Lifecycle struct {
	// Version and Commit identify the running binary.
	Version string
	Commit  string

	// Variant is the running binary's release build, "online" or "offline".
	// An upgrade that names none installs the same build.
	Variant string

	// DataDir is KubeSolo's data directory.
	DataDir string

	// ContainerMode is set when KubeSolo runs in a container, which cannot
	// replace its own image.
	ContainerMode bool

	// StartedWith is the configuration file as KubeSolo read it at start,
	// before flags and the environment were applied over it. A restart is
	// refused when the file now changes a setting KubeSolo would not apply.
	StartedWith *types.Config

	// Spawn starts the upgrade executor on a job file, detached from the
	// KubeSolo service.
	Spawn func(jobFile string) error

	// Health reports whether KubeSolo is working.
	Health func(ctx context.Context) upgrade.Health

	// AgentImage returns the image the Portainer agent Deployment runs, or ""
	// when there is no such Deployment.
	AgentImage func(ctx context.Context) (string, error)
}

func (s *Service) layout() upgrade.Layout {
	return upgrade.NewLayout(s.opts.Lifecycle.DataDir, s.opts.ConfigPath)
}

// handleUpgrade accepts an upgrade and hands it to the executor.
//
// It cannot do the work itself: stopping KubeSolo stops the process serving
// this request. So it checks what it can cheaply — the request, the lock, the
// version — and returns 202. Everything slower, from the download to the
// datastore dry-run, runs in the executor before anything is stopped, and a
// failure there is reported by /api/v1/status as an abort that changed nothing.
func (s *Service) handleUpgrade(w http.ResponseWriter, r *http.Request) {
	lc := s.opts.Lifecycle
	if lc.ContainerMode {
		writeErrorFor(w, r, http.StatusNotImplemented, ErrorResponse{Error: upgrade.ErrContainerMode.Error()})
		return
	}

	body, ok := readBody(w, r)
	if !ok {
		return
	}
	var req upgrade.Request
	dec := json.NewDecoder(bytes.NewReader(body))
	dec.DisallowUnknownFields()
	if err := dec.Decode(&req); err != nil {
		writeErrorFor(w, r, http.StatusBadRequest, ErrorResponse{Error: "body is not a valid upgrade request: " + err.Error()})
		return
	}
	if err := req.Validate(); err != nil {
		writeErrorFor(w, r, http.StatusBadRequest, ErrorResponse{Error: err.Error()})
		return
	}
	// A source with a checksum the caller supplies installs any binary as root,
	// and force installs an older release. The agent acts for a remote Portainer
	// server, so it may only install a newer published release.
	if fromAgentSocket(r) && (req.Source != "" || req.Force) {
		field := "source"
		if req.Source == "" {
			field = "force"
		}
		writeErrorFor(w, r, http.StatusForbidden, ErrorResponse{Field: field, Error: field + " is not accepted on the Portainer agent's socket; run kubesoloctl upgrade on the host instead"})
		return
	}
	if req.Source != "" {
		if fi, err := os.Stat(req.Source); err != nil || !fi.Mode().IsRegular() {
			writeErrorFor(w, r, http.StatusBadRequest, ErrorResponse{Field: "source", Error: fmt.Sprintf("%s is not a file on this host", req.Source)})
			return
		}
	}
	// A request that names no build gets the one running, so an upgrade of
	// the offline build of an air-gapped node does not switch it to the
	// online build, which pulls images at every start.
	if req.Variant == "" && req.Source == "" {
		req.Variant = lc.Variant
	}
	if err := versionAllowed(lc.Version, req); err != nil {
		writeErrorFor(w, r, http.StatusConflict, ErrorResponse{Field: "version", Error: err.Error()})
		return
	}

	s.accept(w, r, upgrade.Job{
		ID: upgrade.NewRunID(), Operation: upgrade.OpUpgrade, Request: req,
		DataDir: lc.DataDir, ConfigFile: s.opts.ConfigPath, From: lc.Version,
	}, nil)
}

// versionAllowed refuses what is not an upgrade unless the caller insists.
func versionAllowed(running string, req upgrade.Request) error {
	if req.Force {
		return nil
	}
	target, _ := upgrade.ParseVersion(req.Version)
	current, err := upgrade.ParseVersion(running)
	switch {
	case err != nil:
		return fmt.Errorf("the running version %q is not a release; set force to replace it", running)
	case target.Compare(current) == 0:
		return fmt.Errorf("%s is already running", running)
	case target.Compare(current) < 0:
		return fmt.Errorf("%s is older than the running %s; a downgrade needs force. To undo the last upgrade, use POST /api/v1/rollback", req.Version, running)
	}
	return nil
}

// timeoutRequest is the optional body of POST /api/v1/rollback and
// POST /api/v1/restart.
type timeoutRequest struct {
	HealthTimeoutSeconds int `json:"healthTimeoutSeconds,omitempty"`
}

// readTimeoutRequest reads an optional timeoutRequest body for op, answering
// 400 itself when it is not valid.
func readTimeoutRequest(w http.ResponseWriter, r *http.Request, op upgrade.Operation) (timeoutRequest, bool) {
	var tr timeoutRequest
	body, ok := readBody(w, r)
	if !ok {
		return tr, false
	}
	if len(bytes.TrimSpace(body)) > 0 {
		dec := json.NewDecoder(bytes.NewReader(body))
		dec.DisallowUnknownFields()
		if err := dec.Decode(&tr); err != nil || dec.More() {
			writeErrorFor(w, r, http.StatusBadRequest, ErrorResponse{Error: fmt.Sprintf("body is not a valid %s request", op)})
			return tr, false
		}
	}
	if err := upgrade.ValidateHealthTimeout(tr.HealthTimeoutSeconds); err != nil {
		writeErrorFor(w, r, http.StatusBadRequest, ErrorResponse{Error: err.Error()})
		return tr, false
	}
	return tr, true
}

// handleRollback restores the version, datastore and configuration file from
// before the last upgrade. Anything written to the cluster since is lost; the
// response and the run log say so.
func (s *Service) handleRollback(w http.ResponseWriter, r *http.Request) {
	lc := s.opts.Lifecycle
	if lc.ContainerMode {
		writeErrorFor(w, r, http.StatusNotImplemented, ErrorResponse{Error: upgrade.ErrContainerMode.Error()})
		return
	}

	rb, ok := readTimeoutRequest(w, r, upgrade.OpRollback)
	if !ok {
		return
	}

	target, err := upgrade.RollbackTarget(s.layout(), lc.Version)
	if err != nil {
		writeErrorFor(w, r, http.StatusConflict, ErrorResponse{Error: err.Error()})
		return
	}

	s.accept(w, r, upgrade.Job{
		ID: upgrade.NewRunID(), Operation: upgrade.OpRollback,
		Request: upgrade.Request{Version: target.From, HealthTimeoutSeconds: rb.HealthTimeoutSeconds},
		DataDir: lc.DataDir, ConfigFile: s.opts.ConfigPath, From: lc.Version,
	}, target)
}

// errContainerRestart is the 501 for a restart in container mode: stopping
// KubeSolo there stops the container, and nothing inside it can start it again.
var errContainerRestart = errors.New("KubeSolo is running in a container, which cannot restart itself; restart the container from the host")

// handleRestart applies the stored configuration by restarting KubeSolo, which
// the executor does for the same reason it does an upgrade: stopping KubeSolo
// stops the process serving this request.
//
// The stored configuration is validated first, the way KubeSolo will at start,
// so a file it would refuse is reported here rather than by a KubeSolo that
// does not come back.
func (s *Service) handleRestart(w http.ResponseWriter, r *http.Request) {
	lc := s.opts.Lifecycle
	if lc.ContainerMode {
		writeErrorFor(w, r, http.StatusNotImplemented, ErrorResponse{Error: errContainerRestart.Error()})
		return
	}

	tr, ok := readTimeoutRequest(w, r, upgrade.OpRestart)
	if !ok {
		return
	}

	// Serialised with configuration changes, so that none lands between the
	// checks below and the run being recorded, after which they are refused.
	s.writeMu.Lock()
	defer s.writeMu.Unlock()

	cfg, err := s.read()
	if err != nil {
		writeErrorFor(w, r, http.StatusUnprocessableEntity, ErrorResponse{Error: "KubeSolo would not start with the stored configuration: " + err.Error()})
		return
	}
	if _, err := config.Validate(cfg, s.opts.Host); err != nil {
		writeErrorFor(w, r, http.StatusUnprocessableEntity, ErrorResponse{Error: "KubeSolo would not start with the stored configuration: " + err.Error()})
		return
	}
	// The API refuses these changes, but the file can be edited by hand. A
	// restart that would start KubeSolo on a new, empty data directory, or
	// report success while ignoring a change, is refused instead.
	var setOnce *config.SetOnceError
	if lc.StartedWith != nil {
		if field, ok := immutableChange(lc.StartedWith, cfg); ok {
			writeErrorFor(w, r, http.StatusConflict, ErrorResponse{
				Field: field,
				Error: fmt.Sprintf("the configuration file changes %s from the value KubeSolo started with, and %s cannot be changed on an existing installation. Put back the value it started with", field, field),
			})
			return
		}
		if err := config.CheckSetOnce(lc.StartedWith, cfg); errors.As(err, &setOnce) {
			writeErrorFor(w, r, http.StatusConflict, ErrorResponse{
				Field: setOnce.Field,
				Error: fmt.Sprintf("the configuration file changes %s from the value KubeSolo started with; %v. Put back the value it started with", setOnce.Field, err),
			})
			return
		}
	}

	s.accept(w, r, upgrade.Job{
		ID: upgrade.NewRunID(), Operation: upgrade.OpRestart,
		Request: upgrade.Request{Version: lc.Version, HealthTimeoutSeconds: tr.HealthTimeoutSeconds},
		DataDir: lc.DataDir, ConfigFile: s.opts.ConfigPath, From: lc.Version,
	}, nil)
}

// accept records the run, starts the executor and answers 202. Taking the lock
// is what makes this the only writer: a second request, or kubesoloctl, finds
// it held or finds the run recorded and in flight.
func (s *Service) accept(w http.ResponseWriter, r *http.Request, job upgrade.Job, target *upgrade.Manifest) {
	l := s.layout()
	lock, err := upgrade.TryLock(l)
	if errors.Is(err, upgrade.ErrBusy) {
		writeErrorFor(w, r, http.StatusConflict, ErrorResponse{Error: upgrade.ErrBusy.Error()})
		return
	}
	if err != nil {
		writeErrorFor(w, r, http.StatusInternalServerError, ErrorResponse{Error: err.Error()})
		return
	}
	defer lock.Unlock()

	state, err := upgrade.LoadState(l)
	if err != nil {
		writeErrorFor(w, r, http.StatusInternalServerError, ErrorResponse{Error: err.Error()})
		return
	}
	if state.InFlight() {
		writeErrorFor(w, r, http.StatusConflict, ErrorResponse{
			Error: fmt.Sprintf("%s (run %s, %s to %s, %s)", upgrade.ErrBusy, state.Current.ID, state.Current.From, state.Current.To, state.Current.Phase),
		})
		return
	}

	jobFile, err := upgrade.WriteJob(l, job)
	if err != nil {
		writeErrorFor(w, r, http.StatusInternalServerError, ErrorResponse{Error: err.Error()})
		return
	}

	now := time.Now().UTC()
	run := &upgrade.Run{
		ID: job.ID, Operation: job.Operation, From: job.From, To: job.Request.Version,
		Phase: upgrade.PhaseQueued, Started: now, Updated: now,
	}
	run.Log("accepted by the API")
	if target != nil {
		run.Log("rolling back to %s restores the datastore as it was when %s was installed; changes made since are lost", target.From, target.To)
	}
	previous := state.Current
	state.Current = run
	if err := upgrade.SaveState(l, state); err != nil {
		_ = os.Remove(jobFile)
		writeErrorFor(w, r, http.StatusInternalServerError, ErrorResponse{Error: err.Error()})
		return
	}

	if err := s.opts.Lifecycle.Spawn(jobFile); err != nil {
		state.Current = previous
		_ = upgrade.SaveState(l, state)
		_ = os.Remove(jobFile)
		writeErrorFor(w, r, http.StatusInternalServerError, ErrorResponse{Error: "could not start the " + string(job.Operation) + ": " + err.Error()})
		return
	}

	record(r, func(rl *requestLog) {
		rl.changed = []string{string(job.Operation) + " " + job.From + " -> " + job.Request.Version}
	})
	w.Header().Set("Location", "/api/v1/status")
	writeJSON(w, http.StatusAccepted, upgrade.Accepted{
		ID: job.ID, Operation: job.Operation, From: job.From, To: job.Request.Version,
		StatusPath: "/api/v1/status",
	})
}

// handleStatus reports the running version, health, the Portainer agent image
// and the upgrade record. The upgrade part comes from disk, so a KubeSolo that
// has just been rolled back can say what happened to it.
func (s *Service) handleStatus(w http.ResponseWriter, r *http.Request) {
	lc := s.opts.Lifecycle
	st := upgrade.Status{
		Version:       lc.Version,
		Commit:        lc.Commit,
		Variant:       lc.Variant,
		ContainerMode: lc.ContainerMode,
		Upgrade:       upgrade.ReadUpgradeStatus(s.layout(), lc.Version),
	}

	// Both checks are bounded well inside the server's write timeout.
	ctx, cancel := context.WithTimeout(r.Context(), 4*time.Second)
	st.Health = lc.Health(ctx)
	cancel()

	if cfg, err := s.read(); err == nil && cfg.Portainer.EdgeID != "" && cfg.Portainer.EdgeKey != "" {
		st.Agent = s.agentStatus(r.Context(), cfg)
	}

	writeJSON(w, http.StatusOK, st)
}

func (s *Service) agentStatus(ctx context.Context, cfg *types.Config) *upgrade.AgentStatus {
	a := &upgrade.AgentStatus{ConfiguredImage: cfg.Portainer.Image}
	if a.ConfiguredImage == "" {
		a.ConfiguredImage = types.DefaultPortainerEdgeImage
	}
	ctx, cancel := context.WithTimeout(ctx, 3*time.Second)
	defer cancel()
	running, err := s.opts.Lifecycle.AgentImage(ctx)
	switch {
	case err != nil:
		a.Detail = "could not read the agent Deployment: " + err.Error()
	case running == "":
		a.Detail = "the agent Deployment does not exist yet"
	default:
		a.RunningImage = running
		a.InSync = running == a.ConfiguredImage
		if !a.InSync {
			// Either the configured image changed and KubeSolo has not
			// restarted since, or Portainer set the Deployment's image, which
			// a restart deliberately leaves alone. Which one is not visible
			// from here, so neither is promised.
			a.Detail = "the agent runs a different image from the configured one: a change to portainer.image is applied when KubeSolo restarts, but an image Portainer set on the Deployment is kept until portainer.image changes again"
		}
	}
	return a
}
