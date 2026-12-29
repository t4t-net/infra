package main

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"strings"
	"time"
)

const defaultTailscaleAPI = "https://api.tailscale.com"

type TailscaleClient struct {
	baseURL    string
	tailnet    string
	token      string
	httpClient *http.Client
}

type Device struct {
	ID       string   `json:"id"`
	NodeID   string   `json:"nodeId"`
	Name     string   `json:"name"`
	Hostname string   `json:"hostname"`
	Tags     []string `json:"tags"`
}

func NewTailscaleClient(ctx context.Context, baseURL, tailnet, apiKey, clientID, clientSecret string, hc *http.Client) (*TailscaleClient, error) {
	if baseURL == "" {
		baseURL = defaultTailscaleAPI
	}
	baseURL = strings.TrimRight(baseURL, "/")
	if tailnet == "" {
		tailnet = "-"
	}

	if hc == nil {
		hc = &http.Client{Timeout: 30 * time.Second}
	}
	token := apiKey
	if token == "" {
		if clientID == "" || clientSecret == "" {
			return nil, fmt.Errorf("missing Tailscale credentials: set TS_OAUTH_CLIENT_ID + TS_OAUTH_CLIENT_SECRET (or TS_API_KEY)")
		}
		var err error
		token, err = exchangeOAuthToken(ctx, hc, baseURL, clientID, clientSecret)
		if err != nil {
			return nil, err
		}
	}

	return &TailscaleClient{
		baseURL:    baseURL,
		tailnet:    tailnet,
		token:      token,
		httpClient: hc,
	}, nil
}

func exchangeOAuthToken(ctx context.Context, hc *http.Client, baseURL, clientID, clientSecret string) (string, error) {
	form := url.Values{
		"grant_type":    {"client_credentials"},
		"client_id":     {clientID},
		"client_secret": {clientSecret},
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, baseURL+"/api/v2/oauth/token", strings.NewReader(form.Encode()))
	if err != nil {
		return "", err
	}
	req.Header.Set("Content-Type", "application/x-www-form-urlencoded")

	resp, err := hc.Do(req)
	if err != nil {
		return "", fmt.Errorf("oauth token request: %w", err)
	}
	defer resp.Body.Close()

	body, err := io.ReadAll(resp.Body)
	if err != nil {
		return "", fmt.Errorf("read oauth token response: %w", err)
	}
	if resp.StatusCode != http.StatusOK {
		return "", fmt.Errorf("oauth token exchange failed (%d): %s", resp.StatusCode, strings.TrimSpace(string(body)))
	}

	var tok struct {
		AccessToken string `json:"access_token"`
	}
	if err := json.Unmarshal(body, &tok); err != nil {
		return "", fmt.Errorf("parse oauth token response: %w", err)
	}
	if tok.AccessToken == "" {
		return "", fmt.Errorf("oauth token response missing access_token")
	}
	return tok.AccessToken, nil
}

func (c *TailscaleClient) do(ctx context.Context, method, path string, body []byte, extraHeaders map[string]string) ([]byte, http.Header, int, error) {
	var bodyReader io.Reader
	if body != nil {
		bodyReader = bytes.NewReader(body)
	}
	req, err := http.NewRequestWithContext(ctx, method, c.baseURL+path, bodyReader)
	if err != nil {
		return nil, nil, 0, err
	}
	req.Header.Set("Authorization", "Bearer "+c.token)
	for k, v := range extraHeaders {
		req.Header.Set(k, v)
	}

	resp, err := c.httpClient.Do(req)
	if err != nil {
		return nil, nil, 0, err
	}
	defer resp.Body.Close()

	respBody, err := io.ReadAll(resp.Body)
	if err != nil {
		return nil, resp.Header, resp.StatusCode, err
	}
	return respBody, resp.Header, resp.StatusCode, nil
}

func (c *TailscaleClient) GetACL(ctx context.Context) (raw []byte, etag string, err error) {
	path := fmt.Sprintf("/api/v2/tailnet/%s/acl", url.PathEscape(c.tailnet))
	body, hdr, status, err := c.do(ctx, http.MethodGet, path, nil, map[string]string{
		"Accept": "application/hujson",
	})
	if err != nil {
		return nil, "", fmt.Errorf("get acl: %w", err)
	}
	if status != http.StatusOK {
		return nil, "", fmt.Errorf("get acl failed (%d): %s", status, strings.TrimSpace(string(body)))
	}
	return body, hdr.Get("ETag"), nil
}

func (c *TailscaleClient) ValidateACL(ctx context.Context, policyJSON []byte) error {
	path := fmt.Sprintf("/api/v2/tailnet/%s/acl/validate", url.PathEscape(c.tailnet))
	body, _, status, err := c.do(ctx, http.MethodPost, path, policyJSON, map[string]string{
		"Content-Type": "application/json",
	})
	if err != nil {
		return fmt.Errorf("validate acl: %w", err)
	}
	// Tailscale returns 200 with {"message": "...", "data": [...]} when ACL tests fail,
	// or 4xx on syntax/schema errors.
	if status != http.StatusOK {
		return fmt.Errorf("acl validation failed (%d): %s", status, strings.TrimSpace(string(body)))
	}
	if len(bytes.TrimSpace(body)) > 0 {
		var result struct {
			Message string `json:"message"`
			Data    any    `json:"data"`
		}
		if err := json.Unmarshal(body, &result); err == nil && result.Message != "" {
			return fmt.Errorf("acl validation rejected: %s (details: %v)", result.Message, result.Data)
		}
	}
	return nil
}

func (c *TailscaleClient) SetACL(ctx context.Context, policyJSON []byte, etag string) error {
	path := fmt.Sprintf("/api/v2/tailnet/%s/acl", url.PathEscape(c.tailnet))
	hdrs := map[string]string{
		"Content-Type": "application/json",
	}
	if etag != "" {
		hdrs["If-Match"] = etag
	}
	body, _, status, err := c.do(ctx, http.MethodPost, path, policyJSON, hdrs)
	if err != nil {
		return fmt.Errorf("set acl: %w", err)
	}
	if status != http.StatusOK {
		return fmt.Errorf("set acl failed (%d): %s", status, strings.TrimSpace(string(body)))
	}
	return nil
}

func (c *TailscaleClient) ListDevices(ctx context.Context) ([]Device, error) {
	path := fmt.Sprintf("/api/v2/tailnet/%s/devices", url.PathEscape(c.tailnet))
	body, _, status, err := c.do(ctx, http.MethodGet, path, nil, map[string]string{
		"Accept": "application/json",
	})
	if err != nil {
		return nil, fmt.Errorf("list devices: %w", err)
	}
	if status != http.StatusOK {
		return nil, fmt.Errorf("list devices failed (%d): %s", status, strings.TrimSpace(string(body)))
	}
	var resp struct {
		Devices []Device `json:"devices"`
	}
	if err := json.Unmarshal(body, &resp); err != nil {
		return nil, fmt.Errorf("parse devices response: %w", err)
	}
	return resp.Devices, nil
}

func (c *TailscaleClient) SetDeviceTags(ctx context.Context, deviceID string, tags []string) error {
	path := fmt.Sprintf("/api/v2/device/%s/tags", url.PathEscape(deviceID))
	payload, err := json.Marshal(struct {
		Tags []string `json:"tags"`
	}{Tags: tags})
	if err != nil {
		return err
	}
	body, _, status, err := c.do(ctx, http.MethodPost, path, payload, map[string]string{
		"Content-Type": "application/json",
	})
	if err != nil {
		return fmt.Errorf("set device tags for %s: %w", deviceID, err)
	}
	if status != http.StatusOK {
		return fmt.Errorf("set device tags for %s failed (%d): %s", deviceID, status, strings.TrimSpace(string(body)))
	}
	return nil
}
