//go:build windows

package windowslan

import (
	"context"
	"os"
	"os/exec"
	"slices"
	"strings"
	"testing"
	"time"
)

const policyFixtureCmdlets = `
function Get-FixtureFirewallRules {
    $rule=[ordered]@{DisplayName=$env:MIMI_FIREWALL_RULE_NAME;Enabled='True';Profile='Private';Direction='Inbound';Action='Allow';Program=$env:MIMI_FIREWALL_AGENT_PATH;RemoteAddress=@('LocalSubnet')}
    if ($case -eq 'no-match') { $rule.Program='other-install.exe' }
    if ($case -eq 'wide') { $rule.RemoteAddress=@('LocalSubnet','Any') }
    [pscustomobject]$rule
    switch ($case) {
        'other-install' { $rule.Program='other-install.exe' }
        'same-program' {}
        'same-name-wide' { $rule.RemoteAddress=@('Any') }
        'unsafe' { $rule.DisplayName='extra'; $rule.Profile='Any' }
        default { return }
    }
    [pscustomobject]$rule
}
function Get-NetFirewallRule {
    [CmdletBinding()]
    param($PolicyStore,$AssociatedNetFirewallApplicationFilter)
    if ($case -eq 'rule-query-failed') { Write-Error 'fixture firewall rule query failed' }
    if ($AssociatedNetFirewallApplicationFilter) { $AssociatedNetFirewallApplicationFilter.Rule }
    else { Get-FixtureFirewallRules }
}
function Get-NetFirewallApplicationFilter {
    [CmdletBinding()]
    param($PolicyStore,[Parameter(ValueFromPipeline=$true)]$Rule)
    process {
        if ($null -ne $Rule) { $Rule | Select-Object Program }
        elseif ($case -eq 'application-query-failed') { Write-Error 'fixture firewall application filter query failed' }
        else { Get-FixtureFirewallRules | ForEach-Object { [pscustomobject]@{Program=$_.Program;Rule=$_} } }
    }
}
function Get-NetFirewallAddressFilter {
    [CmdletBinding()]
    param([Parameter(ValueFromPipeline=$true)]$Rule)
    process { $Rule | Select-Object RemoteAddress }
}
function Get-NetFirewallProfile { [pscustomobject]@{Enabled='True';DefaultInboundAction='Block'} }
function Get-NetRoute { [pscustomobject]@{State='Alive';NextHop='192.168.50.1';InterfaceIndex=1;RouteMetric=1} }
function Get-NetIPInterface {
    param($ConnectionState,$InterfaceIndex,$AddressFamily)
    [pscustomobject]@{InterfaceIndex=1;ConnectionState='Connected';InterfaceMetric=1}
    if ($ConnectionState) { [pscustomobject]@{InterfaceIndex=2;ConnectionState='Connected';InterfaceMetric=2} }
}
function Get-NetIPAddress {
    [pscustomobject]@{InterfaceIndex=1;IPAddress='192.168.50.2'}
    [pscustomobject]@{InterfaceIndex=2;IPAddress='10.3.1.2'}
}
function Get-NetConnectionProfile {
    param($InterfaceIndex)
    $category='Private'
    if ($case -eq 'public') { $category='Public' }
    [pscustomobject]@{InterfaceIndex=1;InterfaceAlias='fixture-1';NetworkCategory=$category}
    if (!$InterfaceIndex -and $case -ne 'unknown') {
        $category='Private'
        if ($case -eq 'mixed') { $category='Public' }
        [pscustomobject]@{InterfaceIndex=2;InterfaceAlias='fixture-2';NetworkCategory=$category}
    }
}
`

// Execute the production PowerShell expression against synthetic cmdlet
// results. No real network, firewall rule, profile or scheduler is touched.
func TestWindowsLANPolicyEvaluatesMixedProfilesAndRuleScope(t *testing.T) {
	expected := []struct {
		name           string
		firewallValid  bool
		profilePrivate bool
		unsafeRules    []string
	}{
		{name: "private", firewallValid: true, profilePrivate: true},
		{name: "public", firewallValid: true},
		{name: "mixed", firewallValid: true},
		{name: "unknown", firewallValid: true},
		{name: "wide", profilePrivate: true, unsafeRules: []string{"policy-fixture"}},
		{name: "unsafe", profilePrivate: true, unsafeRules: []string{"extra"}},
		{name: "other-install", firewallValid: true, profilePrivate: true},
		{name: "same-program", profilePrivate: true, unsafeRules: []string{"policy-fixture"}},
		{name: "same-name-wide", profilePrivate: true, unsafeRules: []string{"policy-fixture"}},
	}
	caseNames := make([]string, 0, len(expected))
	for _, tc := range expected {
		caseNames = append(caseNames, "'"+tc.name+"'")
	}
	script := policyFixtureCmdlets + "\nforeach ($case in @(" + strings.Join(caseNames, ",") + ")) {\n & {\n" + policyScript + "\n}\n}"
	shell, err := systemPowerShell()
	if err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()
	cmd := exec.CommandContext(ctx, shell, "-NoProfile", "-NoLogo", "-NonInteractive", "-Command", script)
	cmd.Env = append(os.Environ(), "MIMI_FIREWALL_RULE_NAME=policy-fixture", "MIMI_FIREWALL_AGENT_PATH=policy-fixture.exe")
	raw, err := cmd.CombinedOutput()
	if err != nil {
		t.Fatalf("fixture evaluation: %v: %s", err, raw)
	}
	rows := strings.Split(strings.TrimSpace(string(raw)), "\n")
	if len(rows) != len(expected) {
		t.Fatalf("wrong result count: %d", len(rows))
	}
	for i, tc := range expected {
		status, err := parseStatus([]byte(rows[i]))
		if err != nil || status.FirewallValid != tc.firewallValid || status.ProfilePrivate != tc.profilePrivate || !slices.Equal(status.UnsafeRules, tc.unsafeRules) {
			t.Fatalf("fixture %s: %+v (%v)", tc.name, status, err)
		}
	}
}

func TestWindowsLANPolicyDistinguishesQueryFailureFromNoMatch(t *testing.T) {
	shell, err := systemPowerShell()
	if err != nil {
		t.Fatal(err)
	}
	for _, tc := range []struct {
		name       string
		diagnostic string
	}{
		{name: "no-match"},
		{name: "rule-query-failed", diagnostic: "fixture firewall rule query failed"},
		{name: "application-query-failed", diagnostic: "fixture firewall application filter query failed"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
			defer cancel()
			script := policyFixtureCmdlets + "\n$case = '" + tc.name + "'\n" + policyScript
			status, err := checkPolicyScript(ctx, shell, "policy-fixture.exe", script)
			if tc.diagnostic != "" {
				if err == nil || !strings.Contains(err.Error(), tc.diagnostic) {
					t.Fatalf("expected query error %q, got %+v (%v)", tc.diagnostic, status, err)
				}
				return
			}
			if err != nil || status.FirewallValid || !status.ProfilePrivate || len(status.UnsafeRules) != 0 {
				t.Fatalf("expected successful inspection with no matching rules, got %+v (%v)", status, err)
			}
		})
	}
}
