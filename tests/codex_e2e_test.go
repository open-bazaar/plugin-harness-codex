package codex_e2e_test

import (
	"bufio"
	"context"
	"database/sql"
	_ "embed"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"net"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"testing"
	"time"

	"github.com/BurntSushi/toml"
	"github.com/google/uuid"
	_ "modernc.org/sqlite"

	bcn "github.com/yuchanns/bazaar-compute-node"
)

//go:embed schema.sql
var sqliteSchema string

// sqliteDB implements bcn.Resolver and bcn.Dialect for the 0.3 SQLite schema.
type sqliteDB struct{ db *sql.DB }

func openSQLite(t *testing.T, path string) sqliteDB {
	t.Helper()
	q := url.Values{"_txlock": {"immediate"}}
	for _, p := range []string{"journal_mode(WAL)", "synchronous(NORMAL)", "busy_timeout(5000)"} {
		q.Add("_pragma", p)
	}
	u := url.URL{Scheme: "file", OmitHost: true, Path: filepath.ToSlash(path), RawQuery: q.Encode()}
	db, err := sql.Open("sqlite", u.String())
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = db.Close() })
	if _, err := db.Exec(sqliteSchema); err != nil {
		t.Fatal(err)
	}
	return sqliteDB{db: db}
}

func (s sqliteDB) Resolve(context.Context, map[string]string) (*sql.DB, error) { return s.db, nil }
func (sqliteDB) Rebind(query string) string                                   { return query }
func (sqliteDB) Contains(expr string) string                                  { return "instr(lower(" + expr + "), lower(?)) > 0" }
func (sqliteDB) CharLength(expr string) string                                { return "LENGTH(" + expr + ")" }
func (sqliteDB) Greatest(exprs ...string) string                              { return "MAX(" + strings.Join(exprs, ", ") + ")" }
func (sqliteDB) Search(rowKey string) (string, func(string) any) {
	return rowKey + " IN (SELECT rowid FROM message_search WHERE message_search MATCH ?)", func(term string) any {
		return `{ body } : "` + strings.ReplaceAll(term, `"`, `""`) + `"`
	}
}

// memConfigSource is an in-memory bcn.ConfigSource.
type memConfigSource struct {
	mu   sync.Mutex
	data []byte
	rev  int
}

func (m *memConfigSource) Load(context.Context) ([]byte, string, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	if m.data == nil {
		return nil, "", nil
	}
	return slices.Clone(m.data), strconv.Itoa(m.rev), nil
}

func (m *memConfigSource) Save(_ context.Context, data []byte, expected string) (string, error) {
	m.mu.Lock()
	defer m.mu.Unlock()
	cur := ""
	if m.data != nil {
		cur = strconv.Itoa(m.rev)
	}
	if expected != cur {
		return "", errors.New("config conflict")
	}
	m.data = slices.Clone(data)
	m.rev++
	return strconv.Itoa(m.rev), nil
}

// strictCodexPlugin wraps the Lua codex plugin with the exact permissions declared in plugin.toml.
type strictCodexPlugin struct {
	*bcn.LuaPlugin
	execAllowed []string
	envAllowed  []string
}

type codexGrant struct {
	workspace   string
	execAllowed []string
	envAllowed  []string
}

func (p *strictCodexPlugin) Grant(inst bcn.Instance) (bcn.Grant, error) {
	return codexGrant{workspace: inst.Workspace, execAllowed: p.execAllowed, envAllowed: p.envAllowed}, nil
}

func (g codexGrant) Module(name string) error {
	if name == "bcn.process" || name == "bcn.fs" {
		return nil
	}
	return fmt.Errorf("codex is not approved to use %s", name)
}

func (g codexGrant) Dial(e bcn.Endpoint) error { return fmt.Errorf("codex is not approved to dial %s", e.Host) }
func (g codexGrant) Exec(c bcn.Command) error {
	if slices.Contains(g.execAllowed, c.Name) {
		return nil
	}
	return fmt.Errorf("codex is not approved to run %s", c.Name)
}
func (g codexGrant) Read(path string) error {
	rel, err := filepath.Rel(g.workspace, path)
	if err == nil && rel != ".." && !strings.HasPrefix(rel, ".."+string(filepath.Separator)) {
		return nil
	}
	return fmt.Errorf("codex is not approved to read %s", path)
}
func (g codexGrant) Call(service, method string) error {
	return fmt.Errorf("codex is not approved to call %s.%s", service, method)
}
func (g codexGrant) Env(field string) error {
	if slices.Contains(g.envAllowed, field) {
		return nil
	}
	return fmt.Errorf("codex is not approved to take %s from env", field)
}

type pluginManifestFile struct {
	Name        string `toml:"name"`
	Version     string `toml:"version"`
	Kind        string `toml:"kind"`
	Main        string `toml:"main"`
	Description string `toml:"description"`
	Permissions struct {
		Exec []string `toml:"exec"`
		Env  []string `toml:"env"`
	} `toml:"permissions"`
	Options map[string]map[string]any `toml:"options"`
}

func loadCodexPlugin(t *testing.T) (*strictCodexPlugin, pluginManifestFile) {
	t.Helper()
	pluginRoot, err := filepath.Abs("..")
	if err != nil {
		t.Fatal(err)
	}
	raw, err := os.ReadFile(filepath.Join(pluginRoot, "plugin.toml"))
	if err != nil {
		t.Fatal(err)
	}
	var mf pluginManifestFile
	meta, err := toml.Decode(string(raw), &mf)
	if err != nil {
		t.Fatalf("parse plugin.toml: %v", err)
	}
	if len(meta.Undecoded()) > 0 {
		t.Fatalf("plugin.toml has undecoded keys: %v", meta.Undecoded())
	}
	if mf.Name != "codex" || mf.Kind != "harness" || mf.Main != "main.lua" {
		t.Fatalf("unexpected manifest: %+v", mf)
	}
	return &strictCodexPlugin{
		LuaPlugin: &bcn.LuaPlugin{
			Manifest: bcn.Manifest{
				Name:    mf.Name,
				Version: mf.Version,
				Kind:    bcn.KindHarness,
				Main:    mf.Main,
			},
			Files:    os.DirFS(pluginRoot),
			Revision: "1",
		},
		execAllowed: mf.Permissions.Exec,
		envAllowed:  mf.Permissions.Env,
	}, mf
}

// auditCollector captures all structured JSON audit events emitted by the node.
type auditCollector struct {
	mu     sync.Mutex
	events []map[string]any
	t      *testing.T
}

func (a *auditCollector) Enabled(context.Context, slog.Level) bool { return true }
func (a *auditCollector) WithAttrs([]slog.Attr) slog.Handler       { return a }
func (a *auditCollector) WithGroup(string) slog.Handler            { return a }
func (a *auditCollector) Handle(_ context.Context, r slog.Record) error {
	pub := ""
	r.Attrs(func(attr slog.Attr) bool {
		if attr.Key == "publisher" {
			pub = attr.Value.String()
		}
		return true
	})
	if pub == "audit" {
		var ev map[string]any
		if err := json.Unmarshal([]byte(r.Message), &ev); err == nil {
			a.mu.Lock()
			a.events = append(a.events, ev)
			t := a.t
			a.mu.Unlock()
			if t != nil {
				switch ev["event_name"] {
				case "harness.session.started", "harness.session.reconciled",
					"harness.started", "harness.completed", "harness.failed",
					"harness.turn.unavailable", "harness.turn.steer.accepted", "harness.turn.steer.not_accepted",
					"approval.requested", "approval.decided":
					t.Logf("[audit] %s", ev["event_name"])
				}
			}
		}
	} else if r.Level >= slog.LevelWarn {
		a.mu.Lock()
		t := a.t
		a.mu.Unlock()
		if t != nil {
			t.Logf("[%s] %s: %s", r.Level, pub, r.Message)
		}
	}
	return nil
}

func (a *auditCollector) byName(name string) []map[string]any {
	a.mu.Lock()
	defer a.mu.Unlock()
	var out []map[string]any
	for _, ev := range a.events {
		if ev["event_name"] == name {
			out = append(out, ev)
		}
	}
	return out
}

// e2eChannel is a GoPlugin channel that delivers inbound human messages, records outbound
// bcc replies, and handles real human approval requests.
type e2eChannel struct {
	mu        sync.Mutex
	peer      bcn.Peer
	inst      bcn.Instance
	prepared  map[string]map[any]any
	nextID    int
	sent      []string
	approvals []map[any]any
	scope     string // approval scope to grant: "once" or "session"
}

func newE2EChannel(scope string) *e2eChannel {
	return &e2eChannel{prepared: map[string]map[any]any{}, scope: scope}
}

func (c *e2eChannel) plugin() bcn.Plugin {
	return &bcn.GoPlugin{
		Name: "e2e-channel", Kind: bcn.KindChannel, Revision: "1",
		New: func(_ context.Context, inst bcn.Instance, peer bcn.Peer) (bcn.Handler, error) {
			c.mu.Lock()
			c.inst, c.peer = inst, peer
			c.mu.Unlock()
			return c, nil
		},
	}
}

func (c *e2eChannel) Close() error { return nil }
func (c *e2eChannel) ready() bool {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.peer != nil
}

func (c *e2eChannel) sendInbound(t *testing.T, threadKey, body string) string {
	t.Helper()
	id := uuid.Must(uuid.NewV7()).String()
	now := time.Now().UnixMilli()
	c.mu.Lock()
	peer, agent := c.peer, c.inst.Agent
	c.mu.Unlock()
	err := peer.Send(".agent."+agent, "inbound", map[string]any{
		"id":                  id,
		"provider_message_id": "pm-" + id,
		"channel_session_id":  threadKey,
		"thread_id":           threadKey,
		"target":              map[string]any{"kind": "dm", "thread_id": "dm:" + threadKey},
		"target_presentation": map[string]any{"handle": "erin", "display_name": "Erin"},
		"sender":              map[string]any{"id": "u-erin", "name": "erin", "kind": "human"},
		"body":                body,
		"occurred_at_ms":      now,
		"received_at_ms":      now,
		"attachments":         []any{},
		"metadata":            map[string]any{"review": "approved"},
	})
	if err != nil {
		t.Fatal(err)
	}
	return id
}

func (c *e2eChannel) sentMessages() []string {
	c.mu.Lock()
	defer c.mu.Unlock()
	return slices.Clone(c.sent)
}

func (c *e2eChannel) approvalCount() int {
	c.mu.Lock()
	defer c.mu.Unlock()
	return len(c.approvals)
}

func (c *e2eChannel) Call(_ context.Context, cmd string, args []any) ([]any, error) {
	c.mu.Lock()
	defer c.mu.Unlock()
	switch cmd {
	case "connect":
		return []any{map[string]any{"id": "e2e-bot", "name": "E2EBot"}}, nil
	case "prepare_send":
		req := args[0].(map[any]any)
		c.nextID++
		id := fmt.Sprintf("send-%d", c.nextID)
		c.prepared[id] = req
		return []any{id, []any{map[string]any{"kind": "message", "message": req}}}, nil
	case "send_part":
		req := c.prepared[args[0].(string)]
		body, _ := req["body"].(string)
		c.sent = append(c.sent, body)
		c.nextID++
		return []any{map[string]any{"status": "confirmed", "provider_message_id": fmt.Sprintf("out-%d", c.nextID)}}, nil
	case "release":
		delete(c.prepared, args[0].(string))
		return nil, nil
	case "request_approval":
		req := args[0].(map[any]any)
		c.approvals = append(c.approvals, req)
		approval, _ := req["approval"].(map[any]any)
		reqID, _ := approval["request_id"].(string)
		scope := c.scope
		if scope == "" {
			scope = "once"
		}
		return []any{map[string]any{
			"request_id":    reqID,
			"decision":      "approved",
			"scope":         scope,
			"decided_at_ms": time.Now().UnixMilli(),
		}}, nil
	case "turn", "reviewed":
		return nil, nil
	}
	return nil, fmt.Errorf("e2eChannel: unexpected command %s", cmd)
}

// ipcCall invokes one NDJSON remote call on home/bcn.sock.
func ipcCall(t *testing.T, sock, service, method string, args ...any) (any, error) {
	t.Helper()
	conn, err := net.DialTimeout("unix", sock, 5*time.Second)
	if err != nil {
		return nil, err
	}
	defer conn.Close()
	_ = conn.SetDeadline(time.Now().Add(30 * time.Second))
	if args == nil {
		args = []any{}
	}
	frame := map[string]any{
		"kind": "call",
		"id":   uuid.NewString(),
		"request": map[string]any{
			"service": service,
			"method":  method,
			"args":    args,
		},
	}
	raw, err := json.Marshal(frame)
	if err != nil {
		return nil, err
	}
	if _, err := conn.Write(append(raw, '\n')); err != nil {
		return nil, err
	}
	line, err := bufio.NewReader(conn).ReadBytes('\n')
	if err != nil {
		return nil, err
	}
	var reply struct {
		Response struct {
			Kind    string `json:"kind"`
			Value   any    `json:"value"`
			Type    string `json:"type"`
			Message string `json:"message"`
		} `json:"response"`
	}
	if err := json.Unmarshal(line, &reply); err != nil {
		return nil, err
	}
	if reply.Response.Kind == "error" {
		return nil, fmt.Errorf("%s: %s", reply.Response.Type, reply.Response.Message)
	}
	return reply.Response.Value, nil
}

func waitUntil(t *testing.T, timeout time.Duration, desc string, fn func() bool) {
	t.Helper()
	deadline := time.Now().Add(timeout)
	for !fn() {
		if time.Now().After(deadline) {
			t.Fatalf("timed out waiting for %s", desc)
		}
		time.Sleep(50 * time.Millisecond)
	}
}

type codexEnv struct {
	home   string
	model  string
	apiKey string
}

// setupIsolatedCodexHome prepares a per-test CODEX_HOME without touching ~/.codex.
// When AI_GATEWAY_BASE_URL is set (CI with setup-ai-gateway), it points Codex at the local gateway;
// otherwise it copies local ~/.codex/auth.json (+ config.toml if present).
func setupIsolatedCodexHome(t *testing.T, promptBCC bool) codexEnv {
	t.Helper()
	if _, err := exec.LookPath("codex"); err != nil {
		t.Fatalf("real codex CLI is required in PATH: %v", err)
	}
	dir := t.TempDir()
	t.Setenv("CODEX_HOME", dir)

	env := codexEnv{home: dir, model: os.Getenv("CODEX_E2E_MODEL")}
	if baseURL := strings.TrimRight(os.Getenv("AI_GATEWAY_BASE_URL"), "/"); baseURL != "" {
		if env.model == "" {
			t.Fatal("CODEX_E2E_MODEL must be set when AI_GATEWAY_BASE_URL is set")
		}
		env.apiKey = os.Getenv("AI_API_KEY")
		if env.apiKey == "" {
			env.apiKey = "gateway-test-key"
		}
		// Deliberately set an invalid inherited OPENAI_API_KEY and pass the real key via api_key_env
		// to verify 0.4's env = ["api_key"] option resolution overrides inherited env.
		t.Setenv("OPENAI_API_KEY", "invalid-inherited-key")
		t.Setenv("CODEX_E2E_API_KEY", env.apiKey)
		cfg := fmt.Sprintf(`model = %q
model_context_window = 131072
model_auto_compact_token_limit = 98304
model_provider = "gateway"

[model_providers.gateway]
name = "Local test gateway"
base_url = %q
env_key = "OPENAI_API_KEY"
wire_api = "responses"
`, env.model, baseURL+"/v1")
		if err := os.WriteFile(filepath.Join(dir, "config.toml"), []byte(cfg), 0o600); err != nil {
			t.Fatal(err)
		}
	} else {
		userHome, err := os.UserHomeDir()
		if err != nil {
			t.Fatal(err)
		}
		srcCodex := filepath.Join(userHome, ".codex")
		for _, name := range []string{"auth.json", "config.toml"} {
			src := filepath.Join(srcCodex, name)
			data, rerr := os.ReadFile(src)
			if rerr == nil {
				if werr := os.WriteFile(filepath.Join(dir, name), data, 0o600); werr != nil {
					t.Fatal(werr)
				}
			}
		}
	}

	if promptBCC {
		rulesDir := filepath.Join(dir, "rules")
		if err := os.MkdirAll(rulesDir, 0o700); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(rulesDir, "bcc.rules"),
			[]byte("prefix_rule(pattern=[\"bcc\"], decision=\"prompt\")\n"), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	return env
}

func startE2ENode(t *testing.T, ch *e2eChannel, audit *auditCollector) (string, *bcn.Node, func()) {
	t.Helper()
	home, err := os.MkdirTemp("", "bcn-codex-")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.RemoveAll(home) })
	db := openSQLite(t, filepath.Join(home, "bcn.sqlite3"))
	codexPlugin, _ := loadCodexPlugin(t)
	node, err := bcn.New(
		bcn.WithHome(home),
		bcn.WithConfigSource(&memConfigSource{}),
		bcn.WithDatabase(db, db),
		bcn.WithLogger(slog.New(audit)),
		bcn.WithPlugin(ch.plugin(), codexPlugin),
	)
	if err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithCancel(context.Background())
	go func() { _ = node.Run(ctx) }()
	stop := func() {
		cancel()
		_ = node.Close()
		audit.mu.Lock()
		audit.t = nil
		audit.mu.Unlock()
	}
	sock := filepath.Join(home, "bcn.sock")
	waitUntil(t, 10*time.Second, "node IPC socket", func() bool {
		_, err := ipcCall(t, sock, "agent-configuration", "list")
		return err == nil
	})
	return sock, node, stop
}

func harnessSpec(cenv codexEnv) map[string]any {
	spec := map[string]any{"kind": "codex"}
	if cenv.model != "" {
		spec["model"] = cenv.model
	}
	if cenv.apiKey != "" {
		spec["api_key_env"] = "CODEX_E2E_API_KEY"
	}
	return spec
}

// findDescendantAppServers returns PIDs of child/descendant `codex app-server` processes of this test PID.
func findDescendantAppServers(t *testing.T) []int {
	t.Helper()
	out, err := exec.Command("ps", "-eo", "pid=,ppid=,args=").Output()
	if err != nil {
		t.Fatalf("ps failed: %v", err)
	}
	type procRow struct {
		pid, ppid int
		args      string
	}
	children := map[int][]procRow{}
	for _, line := range strings.Split(string(out), "\n") {
		fields := strings.Fields(line)
		if len(fields) < 3 {
			continue
		}
		pid, err1 := strconv.Atoi(fields[0])
		ppid, err2 := strconv.Atoi(fields[1])
		if err1 != nil || err2 != nil {
			continue
		}
		children[ppid] = append(children[ppid], procRow{pid: pid, ppid: ppid, args: strings.Join(fields[2:], " ")})
	}
	var matched []int
	queue := []int{os.Getpid()}
	seen := map[int]bool{os.Getpid(): true}
	for len(queue) > 0 {
		cur := queue[0]
		queue = queue[1:]
		for _, ch := range children[cur] {
			if seen[ch.pid] {
				continue
			}
			seen[ch.pid] = true
			queue = append(queue, ch.pid)
			if strings.Contains(ch.args, "app-server") {
				matched = append(matched, ch.pid)
			}
		}
	}
	return matched
}

func TestCodexInspectAndQuotaLive(t *testing.T) {
	cenv := setupIsolatedCodexHome(t, false)
	audit := &auditCollector{t: t}
	ch := newE2EChannel("session")
	sock, _, stop := startE2ENode(t, ch, audit)
	defer stop()

	added, err := ipcCall(t, sock, "agent-configuration", "add", map[string]any{
		"name":    "InspectBot",
		"mode":    "session",
		"sandbox": "workspace-write",
		"channel": []any{map[string]any{"kind": "e2e-channel"}},
		"harness": []any{harnessSpec(cenv)},
	})
	if err != nil {
		t.Fatal(err)
	}
	agentID := added.(map[string]any)["id"].(string)
	waitUntil(t, 10*time.Second, "channel ready", ch.ready)

	// Call agent-activity.agents (which also exercises Codex read_quota when running!).
	act, err := ipcCall(t, sock, "agent-activity", "agents")
	if err != nil {
		t.Fatalf("agent-activity.agents failed: %v", err)
	}
	entry := act.(map[string]any)[agentID].(map[string]any)
	rts := entry["runtimes"].([]any)
	if len(rts) != 1 || rts[0].(map[string]any)["kind"] != "codex" || rts[0].(map[string]any)["state"] != "running" {
		t.Fatalf("unexpected activity runtimes: %+v", rts)
	}

	// Also invoke inspect_harnesses via the test channel's peer!
	ch.mu.Lock()
	peer := ch.peer
	ch.mu.Unlock()
	res, err := peer.Call(context.Background(), ".agent."+agentID, "inspect_harnesses", int64(60000))
	if err != nil {
		t.Fatalf("inspect_harnesses failed: %v", err)
	}
	rawBytes, _ := json.Marshal(normalizeLuaMap(res[0]))
	var items []struct {
		Kind   string `json:"kind"`
		Result struct {
			Available bool   `json:"available"`
			Version   string `json:"version"`
			Models    []any  `json:"models"`
			Error     string `json:"error"`
		} `json:"result"`
	}
	if err := json.Unmarshal(rawBytes, &items); err != nil {
		t.Fatalf("decode inspect result: %v (raw=%s)", err, string(rawBytes))
	}
	if len(items) != 1 || !items[0].Result.Available || items[0].Result.Version == "" {
		t.Fatalf("expected available codex inspection with version, got %s", string(rawBytes))
	}
}

func normalizeLuaMap(v any) any {
	switch x := v.(type) {
	case map[any]any:
		// Check if 1..n sequential array
		n := len(x)
		if n > 0 {
			isArr := true
			for i := int64(1); i <= int64(n); i++ {
				if _, ok := x[i]; !ok {
					isArr = false
					break
				}
			}
			if isArr {
				arr := make([]any, n)
				for i := 0; i < n; i++ {
					arr[i] = normalizeLuaMap(x[int64(i+1)])
				}
				return arr
			}
		}
		m := make(map[string]any, len(x))
		for k, val := range x {
			m[fmt.Sprint(k)] = normalizeLuaMap(val)
		}
		return m
	case []any:
		arr := make([]any, len(x))
		for i, item := range x {
			arr[i] = normalizeLuaMap(item)
		}
		return arr
	default:
		return v
	}
}

func TestCodexLiveMultiTurnAndApproval(t *testing.T) {
	cenv := setupIsolatedCodexHome(t, true)
	audit := &auditCollector{t: t}
	ch := newE2EChannel("once")
	sock, _, stop := startE2ENode(t, ch, audit)
	defer stop()

	added, err := ipcCall(t, sock, "agent-configuration", "add", map[string]any{
		"name":    "MultiTurnBot",
		"mode":    "session",
		"sandbox": "workspace-write",
		"channel": []any{map[string]any{"kind": "e2e-channel"}},
		"harness": []any{harnessSpec(cenv)},
	})
	if err != nil {
		t.Fatal(err)
	}
	agentID := added.(map[string]any)["id"].(string)
	waitUntil(t, 10*time.Second, "channel ready", ch.ready)

	// Turn 1: triggers bcc message check + bcc message send with real approval prompt in workspace-write!
	ch.sendInbound(t, "dm-multi", "Remember the secret token ORBIT-42. Reply to me using `bcc message send` with just: ACK ORBIT-42")
	waitUntil(t, 10*time.Minute, "turn 1 completed and reply sent", func() bool {
		return len(audit.byName("harness.completed")) >= 1 && len(ch.sentMessages()) >= 1
	})
	sent1 := ch.sentMessages()
	if !strings.Contains(strings.ToUpper(strings.Join(sent1, "\n")), "ORBIT-42") {
		t.Fatalf("turn 1 reply missing ORBIT-42: %v", sent1)
	}
	if ch.approvalCount() < 1 || len(audit.byName("approval.requested")) < 1 || len(audit.byName("approval.decided")) < 1 {
		t.Fatalf("expected real command approval in workspace-write, got channel=%d req=%d dec=%d",
			ch.approvalCount(), len(audit.byName("approval.requested")), len(audit.byName("approval.decided")))
	}
	approved := false
	for _, ev := range audit.byName("approval.decided") {
		if p, ok := ev["payload"].(map[string]any); ok && p["decision"] == "approved" {
			approved = true
			break
		}
	}
	if !approved {
		t.Fatalf("expected at least one approved approval.decided event, got %+v", audit.byName("approval.decided"))
	}

	// Turn 2: same thread must reuse the exact same Codex session and recall ORBIT-42!
	prevSent := len(ch.sentMessages())
	ch.sendInbound(t, "dm-multi", "What secret token did I tell you earlier? Reply using `bcc message send` with just the token.")
	waitUntil(t, 10*time.Minute, "turn 2 completed and reply sent", func() bool {
		return len(audit.byName("harness.completed")) >= 2 && len(ch.sentMessages()) > prevSent
	})
	sent2 := ch.sentMessages()[prevSent:]
	if !strings.Contains(strings.ToUpper(strings.Join(sent2, "\n")), "ORBIT-42") {
		t.Fatalf("turn 2 reply did not recall ORBIT-42: %v", sent2)
	}
	if got := len(audit.byName("harness.session.started")); got != 1 {
		t.Fatalf("expected 1 reused Codex session across 2 turns, got %d", got)
	}

	// Verify agent-activity.agents reports non-zero token usage from real Codex usage.updated events!
	waitUntil(t, 10*time.Second, "agent-activity usage", func() bool {
		act, err := ipcCall(t, sock, "agent-activity", "agents")
		if err != nil {
			return false
		}
		entry, _ := act.(map[string]any)[agentID].(map[string]any)
		usage, _ := entry["usage"].(map[string]any)
		if usage == nil {
			return false
		}
		in, _ := usage["input"].(float64)
		out, _ := usage["output"].(float64)
		return in > 0 && out > 0
	})

	// Clean removal must close Codex app-server cleanly with harness.source.closed and zero leaked processes!
	if _, err := ipcCall(t, sock, "agent-configuration", "remove", agentID); err != nil {
		t.Fatal(err)
	}
	waitUntil(t, 15*time.Second, "harness.source.closed", func() bool {
		return len(audit.byName("harness.source.closed")) >= 1
	})
	waitUntil(t, 10*time.Second, "zero leaked codex app-server children", func() bool {
		return len(findDescendantAppServers(t)) == 0
	})
}

func TestCodexLiveMidTurnSteering(t *testing.T) {
	cenv := setupIsolatedCodexHome(t, false)
	audit := &auditCollector{t: t}
	ch := newE2EChannel("session")
	sock, _, stop := startE2ENode(t, ch, audit)
	defer stop()

	if _, err := ipcCall(t, sock, "agent-configuration", "add", map[string]any{
		"name":    "SteerBot",
		"mode":    "session",
		"sandbox": "danger-full-access",
		"channel": []any{map[string]any{"kind": "e2e-channel"}},
		"harness": []any{harnessSpec(cenv)},
	}); err != nil {
		t.Fatal(err)
	}
	waitUntil(t, 10*time.Second, "channel ready", ch.ready)

	// Start a turn that runs `sleep 6` so it remains actively running past the 3s quiet-period steer window.
	ch.sendInbound(t, "dm-steer", "Run `bcc message check`, then run the shell command `sleep 6`, then run `bcc message check` again, and finally send ONE reply via `bcc message send` that includes every marker word I sent you.")
	waitUntil(t, 2*time.Minute, "turn 1 started", func() bool {
		return len(audit.byName("harness.started")) >= 1
	})

	// Deliver mid-turn follow-up message; ActorLoop waits 3s quiet period and steers via real Codex turn/steer!
	ch.sendInbound(t, "dm-steer", "Marker word to include in your reply: STEER-99")
	waitUntil(t, 10*time.Minute, "steer accepted and turn completed", func() bool {
		return len(audit.byName("harness.turn.steer.accepted")) >= 1 &&
			len(audit.byName("harness.completed")) >= 1 &&
			len(ch.sentMessages()) >= 1
	})
	allSent := strings.ToUpper(strings.Join(ch.sentMessages(), "\n"))
	if !strings.Contains(allSent, "STEER-99") {
		t.Fatalf("steered reply missing STEER-99: %v", ch.sentMessages())
	}
}

func TestCodexLiveSessionRecoveryAndRefresh(t *testing.T) {
	cenv := setupIsolatedCodexHome(t, false)
	audit := &auditCollector{t: t}
	ch := newE2EChannel("session")
	sock, _, stop := startE2ENode(t, ch, audit)
	defer stop()

	if _, err := ipcCall(t, sock, "agent-configuration", "add", map[string]any{
		"name":    "RecoveryBot",
		"mode":    "session",
		"sandbox": "danger-full-access",
		"channel": []any{map[string]any{"kind": "e2e-channel"}},
		"harness": []any{harnessSpec(cenv)},
	}); err != nil {
		t.Fatal(err)
	}
	listRes, err := ipcCall(t, sock, "agent-configuration", "list")
	if err != nil {
		t.Fatal(err)
	}
	workspace := listRes.([]any)[0].(map[string]any)["workspace"].(string)
	if err := os.WriteFile(filepath.Join(workspace, "AGENTS.md"), []byte("Keep replies short.\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	waitUntil(t, 10*time.Second, "channel ready", ch.ready)

	// Turn 1: establish session and teach Codex a secret token.
	ch.sendInbound(t, "dm-rec", "Remember the secret token RECOVER-77. Reply OK using `bcc message send`.")
	waitUntil(t, 10*time.Minute, "turn 1 completed", func() bool {
		return len(audit.byName("harness.completed")) >= 1 && len(ch.sentMessages()) >= 1
	})

	// Kill the real codex app-server child process abruptly between turns!
	pids := findDescendantAppServers(t)
	if len(pids) == 0 {
		t.Fatal("expected running codex app-server child process before kill")
	}
	for _, pid := range pids {
		_ = syscall.Kill(pid, syscall.SIGKILL)
	}
	waitUntil(t, 10*time.Second, "killed app-server exited", func() bool {
		return len(findDescendantAppServers(t)) == 0
	})

	// Turn 2: must hit unavailable, reconcile via thread/read + thread/resume on the SAME thread, and recall RECOVER-77!
	prevSent := len(ch.sentMessages())
	ch.sendInbound(t, "dm-rec", "What secret token did I ask you to remember earlier? Reply using `bcc message send` with just the token.")
	waitUntil(t, 10*time.Minute, "turn 2 reconciled and completed", func() bool {
		return len(audit.byName("harness.completed")) >= 2 && len(ch.sentMessages()) > prevSent
	})
	sent2 := ch.sentMessages()[prevSent:]
	if !strings.Contains(strings.ToUpper(strings.Join(sent2, "\n")), "RECOVER-77") {
		t.Fatalf("recovered turn 2 reply missing RECOVER-77: %v", sent2)
	}
	recEvents := audit.byName("harness.session.reconciled")
	if len(recEvents) < 1 {
		t.Fatalf("expected harness.session.reconciled after app-server crash, got 0")
	}
	if recEvents[0]["payload"].(map[string]any)["status"] != "confirmed" {
		t.Fatalf("reconcile status = %v, want confirmed", recEvents[0]["payload"])
	}
	if got := len(audit.byName("harness.session.started")); got != 1 {
		t.Fatalf("session should have been reconciled rather than restarted: started=%d", got)
	}

	// Modify AGENTS.md to trigger fs/watch -> fs/changed -> harness_expire -> fresh session on Turn 3!
	if err := os.WriteFile(filepath.Join(workspace, "AGENTS.md"), []byte("Keep replies very concise.\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	waitUntil(t, 15*time.Second, "fs/changed notification observed", func() bool {
		for _, ev := range audit.byName("harness.source.received") {
			data, _ := ev["payload"].(map[string]any)["data"].(string)
			if strings.Contains(data, "fs/changed") {
				return true
			}
		}
		return false
	})

	prevSent = len(ch.sentMessages())
	ch.sendInbound(t, "dm-rec", "Reply DONE using `bcc message send`.")
	waitUntil(t, 10*time.Minute, "turn 3 completed on refreshed session", func() bool {
		return len(audit.byName("harness.completed")) >= 3 && len(ch.sentMessages()) > prevSent
	})
	if got := len(audit.byName("harness.session.started")); got != 2 {
		t.Fatalf("expected AGENTS.md change to expire session and start session #2, got %d", got)
	}
}

var _ = io.EOF
