package main

import (
	"flag"
	"fmt"
	"log"
	"net"
	"net/netip"
	"path/filepath"
	"strings"
	"time"

	"bosh-dns/dns/config"
	"bosh-dns/dns/config/addresses"
	"bosh-dns/dns/config/handlers"
	"bosh-dns/dns/manager"
	"bosh-dns/dns/server/aliases"
	"bosh-dns/dns/server/healthiness"
	"bosh-dns/dns/server/records"

	"code.cloudfoundry.org/clock"
	"github.com/cloudfoundry/bosh-utils/logger"
	"github.com/cloudfoundry/bosh-utils/system"
	"github.com/miekg/dns"
)

const logTag = "SystemdResolvedUpdater"

// maxLinkDomains is the most domains systemd-resolved accepts on one link.
const maxLinkDomains = 256

var systemdResolvedStubs = []netip.Addr{netip.MustParseAddr("127.0.0.53"), netip.MustParseAddr("127.0.0.54")}

// main loads the bosh-dns configuration, the records, and the handlers, and
// then updates the systemd-resolved domains. It exits with a fatal log when
// any step fails.
func main() {
	var configPath string
	flag.StringVar(&configPath, "config", "", "path to config file")
	flag.Parse()

	boshDnsConfig, err := config.LoadFromFile(configPath)
	if err != nil {
		log.Fatal(err)
	}

	level, err := boshDnsConfig.GetLogLevel()
	if err != nil {
		log.Fatal(err)
	}
	logr := logger.NewLogger(level)

	shutdown := make(chan struct{})
	fileReader := records.NewFileReader(boshDnsConfig.RecordsFile, system.NewOsFileSystem(logr), clock.NewClock(), logr, shutdown)
	fs := system.NewOsFileSystem(logr)
	healthWatcher := healthiness.NewNopHealthWatcher()

	aliasConfiguration, err := aliases.ConfigFromGlob(
		fs,
		aliases.NewFSLoader(fs),
		boshDnsConfig.AliasFilesGlob,
	)
	if err != nil {
		log.Fatal(err)
	}

	filtererFactory := records.NewHealthFiltererFactory(healthWatcher, time.Duration(boshDnsConfig.Health.SynchronousCheckTimeout))

	recordSet, err := records.NewRecordSet(fileReader, aliasConfiguration, healthWatcher, uint(boshDnsConfig.Health.MaxTrackedQueries), shutdown, logr, filtererFactory, records.NewAliasEncoder())
	if err != nil {
		log.Fatal(err)
	}

	handlersConfiguration, err := handlers.ConfigFromGlob(
		fs,
		handlers.NewFSLoader(fs),
		boshDnsConfig.HandlersFilesGlob,
	)
	if err != nil {
		log.Fatal(err)
	}

	recursorReader := serverRecursorReader{
		address:            boshDnsConfig.Address,
		addressesFilesGlob: boshDnsConfig.AddressesFilesGlob,
		fs:                 fs,
		dnsManager:         manager.NewResolvConfManager(boshDnsConfig.Address, clock.NewClock(), fs, system.NewExecCmdRunner(logr)),
	}

	systemdResolvedManager := manager.NewSystemdResolvedManager(system.NewExecCmdRunner(logr))
	err = updateSystemdResolved(systemdResolvedManager, boshDnsConfig, ownAliasSuffixFile(configPath), handlersConfiguration, recordSet, fs, recursorReader, logr)
	if err != nil {
		log.Fatal(err)
	}
	close(shutdown)
}

// updateSystemdResolved sends the domains for this configuration to
// systemd-resolved, and does nothing when systemd-resolved is not configured.
// It warns when there are more distinct domains than one link accepts, and
// still sends them. It returns the error from the manager.
func updateSystemdResolved(systemdResolvedManager manager.SystemdResolvedManager, cfg config.Config, ownSuffixFile string, handlersConfiguration handlers.HandlerConfigs, recordSet *records.RecordSet, fs system.FileSystem, recursorReader config.RecursorReader, logr logger.Logger) error {
	if !cfg.ConfigureSystemdResolved {
		return nil
	}

	domains := domainsFromConfig(cfg, ownSuffixFile, handlersConfiguration.HandlerDomains(), recordSet, fs, recursorReader, logr)

	distinct := map[string]bool{}
	for _, domain := range domains {
		distinct[dns.CanonicalName(domain)] = true
	}
	if len(distinct) > maxLinkDomains {
		logr.Warn(logTag, "Sending %d domains to systemd-resolved, which accepts at most %d on one link, so resolvectl is expected to fail. Set systemd_resolved.routing_domains to register a shared parent domain in place of the names under it.", len(distinct), maxLinkDomains)
	}

	return systemdResolvedManager.UpdateDomains(domains)
}

// ownAliasSuffixFile returns the path of this job's alias_suffixes.json,
// which sits in the dns directory beside the directory that holds the config.
func ownAliasSuffixFile(configPath string) string {
	return filepath.Join(filepath.Dir(filepath.Dir(configPath)), "dns", "alias_suffixes.json")
}

// aliasSuffixFilesGlob returns the configured alias suffix files glob. When
// none is configured, it returns the default under the jobs directory, or an
// empty glob if there is no jobs directory.
func aliasSuffixFilesGlob(cfg config.Config) string {
	if cfg.AliasSuffixFilesGlob != "" || cfg.JobsDir == "" {
		return cfg.AliasSuffixFilesGlob
	}
	return filepath.Join(cfg.JobsDir, "*", "dns", "alias_suffixes.json")
}

// serverRecursorReader reads the recursors that the bosh-dns server
// discovers when recursors is empty, skipping its own listen addresses the
// way the server does. It loads the addresses files when it is read, so a
// failure there is a failure to discover the recursors.
type serverRecursorReader struct {
	address            string
	addressesFilesGlob string
	fs                 system.FileSystem
	// dnsManager is only read, so the updater never writes resolv.conf.
	dnsManager manager.DNSManager
}

// Get returns the recursors that the bosh-dns server reads from resolv.conf.
func (r serverRecursorReader) Get() ([]string, error) {
	addressConfiguration, err := addresses.ConfigFromGlob(r.fs, addresses.NewFSLoader(r.fs), r.addressesFilesGlob)
	if err != nil {
		return nil, err
	}

	listenIPs := []string{r.address}
	for _, addr := range addressConfiguration {
		listenIPs = append(listenIPs, addr.Address)
	}

	return config.NewRecursorReader(r.dnsManager, listenIPs).Get()
}

// domainsFromConfig logs and skips suffixes and routing domains that cannot
// be used. It ignores all of them when bosh-dns can forward to the
// systemd-resolved stub resolver, or when it cannot tell, because a name that
// bosh-dns cannot answer would then loop between the two.
func domainsFromConfig(cfg config.Config, ownSuffixFile string, handlerDomains []string, recordSet *records.RecordSet, fs system.FileSystem, recursorReader config.RecursorReader, logr logger.Logger) []string {
	var routingDomains []string
	for _, rawRoutingDomain := range cfg.SystemdResolvedRoutingDomains {
		routingDomain, err := aliases.CanonicalDomain(rawRoutingDomain)
		if err != nil {
			logr.Warn(logTag, "Ignoring the systemd_resolved.routing_domains entry %q: %s", rawRoutingDomain, err)
			continue
		}
		routingDomains = append(routingDomains, routingDomain)
	}

	suffixes := aliases.SuffixesFromGlob(fs, aliases.NewFSSuffixesLoader(fs), ownSuffixFile, aliasSuffixFilesGlob(cfg), logr)

	domains, registered := systemdResolvedDomains(handlerDomains, recordSet, suffixes, cfg.UpcheckDomains, routingDomains)
	// With no suffix applied and no routing domains, this is master's list
	// either way, so there is no need to read the recursors.
	if !registered && len(routingDomains) == 0 {
		return domains
	}

	forwards, err := forwardsToStubResolver(cfg, recursorReader)
	if !forwards {
		return domains
	}

	if registered {
		reason := "bosh-dns can forward to the systemd-resolved stub resolver"
		if err != nil {
			reason = fmt.Sprintf("bosh-dns could not work out its recursors (%s), so it may forward to the systemd-resolved stub resolver", err)
		}
		logr.Warn(logTag, "Ignoring alias suffixes and systemd_resolved.routing_domains because %s, which would send a name in those domains that bosh-dns cannot answer back to bosh-dns. Set disable_recursors: true, or set recursors that do not include 127.0.0.53 or 127.0.0.54.", reason)
	}
	domains, _ = systemdResolvedDomains(handlerDomains, recordSet, aliases.NewSuffixes(), cfg.UpcheckDomains, nil)

	return domains
}

// forwardsToStubResolver reports whether bosh-dns can forward to the
// systemd-resolved stub resolver. It judges the recursors the server ends up
// with, read by the reader when recursors is empty and filtered by the
// server's exclusion rules, and it reports true with the error when they
// cannot be worked out.
func forwardsToStubResolver(cfg config.Config, recursorReader config.RecursorReader) (bool, error) {
	if !cfg.ConfigureSystemdResolved || cfg.DisableRecursors {
		return false, nil
	}

	// cfg is a copy, so these changes stay out of the caller's config. Ports
	// are added the way config.LoadFromFile adds them, because exclusion
	// compares exact strings.
	var err error
	if cfg.Recursors, err = config.AppendDefaultDNSPortIfMissing(cfg.Recursors); err != nil {
		return true, err
	}
	if cfg.ExcludedRecursors, err = config.AppendDefaultDNSPortIfMissing(cfg.ExcludedRecursors); err != nil {
		return true, err
	}
	if err = config.ConfigureRecursors(recursorReader, &cfg); err != nil {
		return true, err
	}

	for _, recursor := range cfg.Recursors {
		if _, ok := stubResolver(recursor); ok {
			return true, nil
		}
		if !isIPLiteralRecursor(recursor) {
			// A recursor named by a hostname could resolve to a stub address,
			// and the server dials it by name. We can't tell from here, so we
			// treat it as if it might forward to the stub.
			return true, nil
		}
	}

	return false, nil
}

// isIPLiteralRecursor reports whether the recursor's host is a literal IP
// address. A recursor whose host is a name could resolve to a stub address, so
// the caller treats one as possibly forwarding to the stub. It uses net/netip,
// which accepts a zone-scoped literal such as fe80::1%eth0 that net.ParseIP
// rejects.
func isIPLiteralRecursor(recursor string) bool {
	host, _, err := net.SplitHostPort(recursor)
	if err != nil {
		host = recursor
	}
	_, err = netip.ParseAddr(host)
	return err == nil
}

// stubResolver reports which systemd-resolved stub address a recursor names,
// where the recursor is an address with an optional port that defaults to 53.
// It returns false for any other address or port. The port is compared by its
// resolved number, not its spelling, because the server dials the recursor and
// Go reads a port such as "053" as 53. The host is unmapped and its zone is
// dropped, so a stub written as an IPv4-mapped or zone-scoped form, such as
// [::ffff:127.0.0.53%lo]:53 which Go dials as 127.0.0.53, is still recognised.
func stubResolver(recursor string) (string, bool) {
	host, port, err := net.SplitHostPort(recursor)
	if err != nil {
		host, port = recursor, "53"
	}

	addr, err := netip.ParseAddr(host)
	if err != nil || !isDNSPort(port) {
		return "", false
	}

	addr = addr.Unmap().WithZone("")
	for _, stub := range systemdResolvedStubs {
		if addr == stub {
			return stub.String(), true
		}
	}

	return "", false
}

// isDNSPort reports whether the port resolves to 53. It uses the same lookup
// the server's dialer does, so a numeric spelling such as "053" and a service
// name such as "domain" both count, and the stub is not missed when a recursor
// names port 53 in one of those forms.
func isDNSPort(port string) bool {
	n, err := net.LookupPort("udp", port)
	return err == nil && n == 53
}

// systemdResolvedDomains replaces each name with the longest routing domain
// it equals or sits under, and drops duplicates. The bool reports whether a
// suffix or a routing domain changed anything.
func systemdResolvedDomains(handlerDomains []string, recordSet *records.RecordSet, suffixes aliases.Suffixes, upcheckDomains []string, routingDomains []string) ([]string, bool) {
	var domains []string

	recordSetDomains, suffixed := recordSet.SystemdResolvedDomains(suffixes)

	domains = append(domains, handlerDomains...)
	domains = append(domains, recordSetDomains...)
	domains = append(domains, parentDomains(upcheckDomains)...)

	if len(routingDomains) == 0 && !suffixed {
		return domains, false
	}

	registered := suffixed
	seen := map[string]bool{}
	var uniqueDomains []string
	for _, domain := range domains {
		domain, matched := routingDomainFor(domain, routingDomains)
		registered = registered || matched

		if seen[domain] {
			continue
		}

		seen[domain] = true
		uniqueDomains = append(uniqueDomains, domain)
	}

	return uniqueDomains, registered
}

// routingDomainFor returns the routing domain with the most labels that the
// domain equals or sits under. It returns the domain unchanged and false when
// no routing domain applies.
func routingDomainFor(domain string, routingDomains []string) (string, bool) {
	name := dns.CanonicalName(domain)
	match := domain
	matchLabels := 0

	for _, routingDomain := range routingDomains {
		labels := dns.CountLabel(routingDomain)
		if labels > matchLabels && dns.IsSubDomain(routingDomain, name) {
			match = routingDomain
			matchLabels = labels
		}
	}

	return match, matchLabels > 0
}

func parentDomains(fqdns []string) []string {
	var parents []string
	for _, fqdn := range fqdns {
		if dotIdx := strings.Index(fqdn, "."); dotIdx >= 0 && dotIdx+1 < len(fqdn) {
			parents = append(parents, fqdn[dotIdx+1:])
		}
	}
	return parents
}
