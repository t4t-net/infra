package main

import (
	"bytes"
	"context"
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"net/http"
	"os"
	"slices"
	"strings"
)

type Options struct {
	BasePath    string
	DesiredPath string
	Tailnet     string
	APIURL      string
	DryRun      bool
	MergeOnly   bool
	SkipTags    bool
	HTTPClient  *http.Client
}

func main() {
	var opts Options
	flag.StringVar(&opts.BasePath, "base", "", "path to base HuJSON/JSON policy (e.g. rendered from OpenBao); '-' for stdin")
	flag.StringVar(&opts.DesiredPath, "desired", "", "path to Nix-generated desired state JSON")
	flag.StringVar(&opts.Tailnet, "tailnet", "-", "tailnet name or '-' for the authenticated tailnet")
	flag.StringVar(&opts.APIURL, "api-url", defaultTailscaleAPI, "Tailscale API base URL")
	flag.BoolVar(&opts.DryRun, "dry-run", false, "validate and print diffs without applying changes")
	flag.BoolVar(&opts.MergeOnly, "merge-only", false, "only merge base + desired policy and print JSON to stdout")
	flag.BoolVar(&opts.SkipTags, "skip-tags", false, "skip reconciling device tags")
	flag.Parse()

	if err := run(context.Background(), opts, os.Stdout, os.Stderr); err != nil {
		fmt.Fprintf(os.Stderr, "tailscale-acl-sync: %v\n", err)
		os.Exit(1)
	}
}

func run(ctx context.Context, opts Options, stdout, stderr io.Writer) error {
	if opts.BasePath == "" {
		return fmt.Errorf("--base is required")
	}
	if opts.DesiredPath == "" {
		return fmt.Errorf("--desired is required")
	}

	var baseBytes []byte
	var err error
	if opts.BasePath == "-" {
		baseBytes, err = io.ReadAll(os.Stdin)
	} else {
		baseBytes, err = os.ReadFile(opts.BasePath)
	}
	if err != nil {
		return fmt.Errorf("read base policy: %w", err)
	}

	desiredBytes, err := os.ReadFile(opts.DesiredPath)
	if err != nil {
		return fmt.Errorf("read desired state: %w", err)
	}
	var desired DesiredState
	if err := json.Unmarshal(desiredBytes, &desired); err != nil {
		return fmt.Errorf("parse desired state: %w", err)
	}

	merged, err := MergePolicy(baseBytes, desired.Policy)
	if err != nil {
		return err
	}
	mergedPretty, err := PrettyJSON(merged)
	if err != nil {
		return fmt.Errorf("format merged policy: %w", err)
	}

	if opts.MergeOnly {
		_, err = stdout.Write(mergedPretty)
		return err
	}

	client, err := NewTailscaleClient(
		ctx,
		opts.APIURL,
		opts.Tailnet,
		os.Getenv("TS_API_KEY"),
		os.Getenv("TS_OAUTH_CLIENT_ID"),
		os.Getenv("TS_OAUTH_CLIENT_SECRET"),
		opts.HTTPClient,
	)
	if err != nil {
		return err
	}

	// Step 1: ACL sync (must happen before device tag sync so newly introduced tagOwners exist).
	liveRaw, etag, err := client.GetACL(ctx)
	if err != nil {
		return err
	}

	liveCanon, err := CanonicalJSON(liveRaw)
	if err != nil {
		return fmt.Errorf("canonicalize live acl: %w", err)
	}
	mergedCanon, err := CanonicalJSON(mergedPretty)
	if err != nil {
		return fmt.Errorf("canonicalize merged acl: %w", err)
	}

	if bytes.Equal(liveCanon, mergedCanon) {
		fmt.Fprintln(stdout, "acl: already up to date")
	} else {
		if err := client.ValidateACL(ctx, mergedPretty); err != nil {
			return err
		}
		if opts.DryRun {
			var liveObj any
			_ = json.Unmarshal(liveCanon, &liveObj)
			livePretty, _ := PrettyJSON(liveObj)
			fmt.Fprintln(stdout, "acl: validation passed; diff (live -> desired):")
			fmt.Fprint(stdout, FormatLineDiff(string(livePretty), string(mergedPretty)))
		} else {
			if err := client.SetACL(ctx, mergedPretty, etag); err != nil {
				return err
			}
			fmt.Fprintln(stdout, "acl: updated successfully")
		}
	}

	// Step 2: Reconcile device tags for hosts declared in NixOS.
	if opts.SkipTags || len(desired.DeviceTags) == 0 {
		return nil
	}

	return reconcileDeviceTags(ctx, client, desired.DeviceTags, desired.DeviceNodeIds, opts.DryRun, stdout, stderr)
}

func sharesAnyTag(a, b []string) bool {
	for _, t := range a {
		if slices.Contains(b, t) {
			return true
		}
	}
	return false
}

func reconcileDeviceTags(ctx context.Context, client *TailscaleClient, desired map[string][]string, pinnedNodeIDs map[string]string, dryRun bool, stdout, stderr io.Writer) error {
	devices, err := client.ListDevices(ctx)
	if err != nil {
		return err
	}

	byHost := map[string][]Device{}
	for _, d := range devices {
		key := strings.ToLower(d.Hostname)
		byHost[key] = append(byHost[key], d)
	}

	hosts := make([]string, 0, len(desired))
	for h := range desired {
		hosts = append(hosts, h)
	}
	slices.Sort(hosts)

	var errs []string
	for _, host := range hosts {
		wantTags := NormalizeTags(desired[host])
		pinnedID := strings.TrimSpace(pinnedNodeIDs[host])
		var dev Device

		if pinnedID != "" {
			// Pinned nodeId: bind strictly to immutable device identity, never hostname.
			var matches []Device
			for _, d := range devices {
				if d.NodeID == pinnedID || d.ID == pinnedID {
					matches = append(matches, d)
				}
			}
			if len(matches) == 0 {
				fmt.Fprintf(stderr, "tags: warning: host %q pinned to nodeId %q not found in tailnet, skipping\n", host, pinnedID)
				continue
			}
			if len(matches) > 1 {
				fmt.Fprintf(stderr, "tags: warning: multiple tailnet devices match pinned nodeId %q for host %q (%d found), skipping\n", pinnedID, host, len(matches))
				continue
			}
			dev = matches[0]
		} else {
			matches := byHost[strings.ToLower(host)]
			if len(matches) == 0 {
				fmt.Fprintf(stderr, "tags: warning: host %q not found in tailnet, skipping\n", host)
				continue
			}
			if len(matches) > 1 {
				fmt.Fprintf(stderr, "tags: warning: multiple tailnet devices match hostname %q (%d found), skipping\n", host, len(matches))
				continue
			}
			dev = matches[0]

			if dev.Name != "" {
				nameLabel := strings.ToLower(strings.Split(dev.Name, ".")[0])
				if nameLabel != strings.ToLower(host) {
					fmt.Fprintf(stderr, "tags: warning: security: device hostname %q has MagicDNS name %q not matching host %q, skipping (pin nodeId to bind explicitly)\n", dev.Hostname, dev.Name, host)
					continue
				}
			}

			curTags := NormalizeTags(dev.Tags)
			if len(curTags) == 0 {
				fmt.Fprintf(stderr, "tags: warning: security: refusing to tag untagged device %q (enroll via a pre-tagged auth key or pin nodeId explicitly)\n", host)
				continue
			}
			if !sharesAnyTag(curTags, wantTags) {
				fmt.Fprintf(stderr, "tags: warning: security: refusing cross-tier tag escalation for device %q: existing tags %v share no tag with desired tags %v (pin nodeId to bind explicitly)\n", host, curTags, wantTags)
				continue
			}
		}

		curTags := NormalizeTags(dev.Tags)
		if slices.Equal(curTags, wantTags) {
			fmt.Fprintf(stdout, "tags: %s already up to date (%v)\n", host, wantTags)
			continue
		}

		if dryRun {
			fmt.Fprintf(stdout, "tags: %s (dry-run): %v -> %v\n", host, curTags, wantTags)
			continue
		}

		if err := client.SetDeviceTags(ctx, dev.ID, wantTags); err != nil {
			errs = append(errs, fmt.Sprintf("%s: %v", host, err))
			continue
		}
		fmt.Fprintf(stdout, "tags: %s updated: %v -> %v\n", host, curTags, wantTags)
	}

	if len(errs) > 0 {
		return fmt.Errorf("device tag sync failed for %d host(s): %s", len(errs), strings.Join(errs, "; "))
	}
	return nil
}
