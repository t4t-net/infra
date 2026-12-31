package main

import (
	"bytes"
	"encoding/json"
	"fmt"
	"slices"
	"strings"

	"github.com/tailscale/hujson"
)

type DesiredState struct {
	Policy        PolicyFragment      `json:"policy"`
	DeviceTags    map[string][]string `json:"deviceTags"`
	DeviceNodeIds map[string]string   `json:"deviceNodeIds,omitempty"`
}

type PolicyFragment struct {
	TagOwners     map[string][]string `json:"tagOwners,omitempty"`
	Groups        map[string][]string `json:"groups,omitempty"`
	Hosts         map[string]string   `json:"hosts,omitempty"`
	Grants        []map[string]any    `json:"grants,omitempty"`
	ACLs          []map[string]any    `json:"acls,omitempty"`
	SSH           []map[string]any    `json:"ssh,omitempty"`
	Tests         []map[string]any    `json:"tests,omitempty"`
	AutoApprovers *AutoApprovers      `json:"autoApprovers,omitempty"`
}

type AutoApprovers struct {
	Routes   map[string][]string `json:"routes,omitempty"`
	ExitNode []string            `json:"exitNode,omitempty"`
	Services map[string][]string `json:"services,omitempty"`
}

// MergePolicy merges a HuJSON base policy (from OpenBao) with a Nix-generated
// policy fragment, preserving all unknown fields in the base policy.
func MergePolicy(baseHuJSON []byte, frag PolicyFragment) (map[string]any, error) {
	base := map[string]any{}
	if len(bytes.TrimSpace(baseHuJSON)) > 0 {
		std, err := hujson.Standardize(bytes.Clone(baseHuJSON))
		if err != nil {
			return nil, fmt.Errorf("parse base hujson: %w", err)
		}
		if err := json.Unmarshal(std, &base); err != nil {
			return nil, fmt.Errorf("unmarshal base policy: %w", err)
		}
	}

	if err := mergeStringListMap(base, "tagOwners", frag.TagOwners); err != nil {
		return nil, err
	}
	if err := mergeStringListMap(base, "groups", frag.Groups); err != nil {
		return nil, err
	}
	if err := mergeStringMap(base, "hosts", frag.Hosts); err != nil {
		return nil, err
	}
	if err := mergeObjectList(base, "grants", frag.Grants); err != nil {
		return nil, err
	}
	if err := mergeObjectList(base, "acls", frag.ACLs); err != nil {
		return nil, err
	}
	if err := mergeObjectList(base, "ssh", frag.SSH); err != nil {
		return nil, err
	}
	if err := mergeObjectList(base, "tests", frag.Tests); err != nil {
		return nil, err
	}
	if frag.AutoApprovers != nil {
		if err := mergeAutoApprovers(base, frag.AutoApprovers); err != nil {
			return nil, err
		}
	}

	return base, nil
}

func mergeAutoApprovers(base map[string]any, frag *AutoApprovers) error {
	if len(frag.Routes) == 0 && len(frag.ExitNode) == 0 && len(frag.Services) == 0 {
		return nil
	}
	aa := map[string]any{}
	if existing, ok := base["autoApprovers"]; ok && existing != nil {
		m, ok := existing.(map[string]any)
		if !ok {
			return fmt.Errorf("base autoApprovers is %T, expected object", existing)
		}
		for k, v := range m {
			aa[k] = v
		}
	}

	if err := mergeStringListMap(aa, "routes", frag.Routes); err != nil {
		return fmt.Errorf("autoApprovers: %w", err)
	}
	if err := mergeStringListMap(aa, "services", frag.Services); err != nil {
		return fmt.Errorf("autoApprovers: %w", err)
	}
	if len(frag.ExitNode) > 0 {
		var cur []string
		if existing, ok := aa["exitNode"]; ok && existing != nil {
			var err error
			cur, err = asStringSlice(existing, "autoApprovers.exitNode")
			if err != nil {
				return err
			}
		}
		aa["exitNode"] = unionSortedStrings(cur, frag.ExitNode)
	}

	if len(aa) > 0 {
		base["autoApprovers"] = aa
	}
	return nil
}

func mergeStringListMap(dst map[string]any, key string, add map[string][]string) error {
	if len(add) == 0 {
		return nil
	}
	out := map[string][]string{}
	if existing, ok := dst[key]; ok && existing != nil {
		m, ok := existing.(map[string]any)
		if !ok {
			return fmt.Errorf("base %s is %T, expected object", key, existing)
		}
		for k, v := range m {
			sl, err := asStringSlice(v, fmt.Sprintf("%s[%q]", key, k))
			if err != nil {
				return err
			}
			out[k] = sl
		}
	}
	for k, vals := range add {
		out[k] = unionSortedStrings(out[k], vals)
	}
	dst[key] = out
	return nil
}

func mergeStringMap(dst map[string]any, key string, add map[string]string) error {
	if len(add) == 0 {
		return nil
	}
	out := map[string]string{}
	if existing, ok := dst[key]; ok && existing != nil {
		m, ok := existing.(map[string]any)
		if !ok {
			return fmt.Errorf("base %s is %T, expected object", key, existing)
		}
		for k, v := range m {
			s, ok := v.(string)
			if !ok {
				return fmt.Errorf("base %s[%q] is %T, expected string", key, k, v)
			}
			out[k] = s
		}
	}
	for k, v := range add {
		if prev, exists := out[k]; exists && prev != v {
			return fmt.Errorf("conflicting %s[%q]: base has %q, nix has %q", key, k, prev, v)
		}
		out[k] = v
	}
	dst[key] = out
	return nil
}

func mergeObjectList(dst map[string]any, key string, add []map[string]any) error {
	if len(add) == 0 {
		return nil
	}
	var out []any
	seen := map[string]struct{}{}

	if existing, ok := dst[key]; ok && existing != nil {
		sl, ok := existing.([]any)
		if !ok {
			return fmt.Errorf("base %s is %T, expected array", key, existing)
		}
		for _, item := range sl {
			canon, err := json.Marshal(item)
			if err != nil {
				return fmt.Errorf("marshal %s item: %w", key, err)
			}
			seen[string(canon)] = struct{}{}
			out = append(out, item)
		}
	}

	for _, item := range add {
		canon, err := json.Marshal(item)
		if err != nil {
			return fmt.Errorf("marshal nix %s item: %w", key, err)
		}
		if _, dup := seen[string(canon)]; dup {
			continue
		}
		seen[string(canon)] = struct{}{}
		out = append(out, item)
	}
	dst[key] = out
	return nil
}

func asStringSlice(v any, field string) ([]string, error) {
	switch tv := v.(type) {
	case []string:
		return slices.Clone(tv), nil
	case []any:
		res := make([]string, len(tv))
		for i, e := range tv {
			s, ok := e.(string)
			if !ok {
				return nil, fmt.Errorf("%s[%d] is %T, expected string", field, i, e)
			}
			res[i] = s
		}
		return res, nil
	default:
		return nil, fmt.Errorf("%s is %T, expected array of strings", field, v)
	}
}

func unionSortedStrings(a, b []string) []string {
	seen := make(map[string]struct{}, len(a)+len(b))
	out := make([]string, 0, len(a)+len(b))
	for _, s := range a {
		if _, ok := seen[s]; !ok {
			seen[s] = struct{}{}
			out = append(out, s)
		}
	}
	for _, s := range b {
		if _, ok := seen[s]; !ok {
			seen[s] = struct{}{}
			out = append(out, s)
		}
	}
	slices.Sort(out)
	return out
}

// CanonicalJSON standardizes HuJSON (if any) and produces deterministic
// compact JSON with sorted keys for equality comparison.
func CanonicalJSON(raw []byte) ([]byte, error) {
	std, err := hujson.Standardize(bytes.Clone(raw))
	if err != nil {
		return nil, err
	}
	var v any
	if err := json.Unmarshal(std, &v); err != nil {
		return nil, err
	}
	return json.Marshal(v)
}

// PrettyJSON formats any JSON/HuJSON value deterministically for human output.
func PrettyJSON(v any) ([]byte, error) {
	b, err := json.MarshalIndent(v, "", "  ")
	if err != nil {
		return nil, err
	}
	return append(b, '\n'), nil
}

// NormalizeTags deduplicates and sorts tags for comparison.
func NormalizeTags(tags []string) []string {
	return unionSortedStrings(nil, tags)
}

// FormatLineDiff produces a readable line-level diff between old and new text.
func FormatLineDiff(oldText, newText string) string {
	oldLines := strings.Split(strings.TrimSuffix(oldText, "\n"), "\n")
	newLines := strings.Split(strings.TrimSuffix(newText, "\n"), "\n")

	// Simple LCS diff — policies are a few hundred lines at most.
	n, m := len(oldLines), len(newLines)
	dp := make([][]int, n+1)
	for i := range dp {
		dp[i] = make([]int, m+1)
	}
	for i := n - 1; i >= 0; i-- {
		for j := m - 1; j >= 0; j-- {
			if oldLines[i] == newLines[j] {
				dp[i][j] = dp[i+1][j+1] + 1
			} else if dp[i+1][j] >= dp[i][j+1] {
				dp[i][j] = dp[i+1][j]
			} else {
				dp[i][j] = dp[i][j+1]
			}
		}
	}

	var buf strings.Builder
	i, j := 0, 0
	for i < n || j < m {
		if i < n && j < m && oldLines[i] == newLines[j] {
			buf.WriteString("  " + oldLines[i] + "\n")
			i++
			j++
		} else if j < m && (i == n || dp[i][j+1] >= dp[i+1][j]) {
			buf.WriteString("+ " + newLines[j] + "\n")
			j++
		} else {
			buf.WriteString("- " + oldLines[i] + "\n")
			i++
		}
	}
	return buf.String()
}
