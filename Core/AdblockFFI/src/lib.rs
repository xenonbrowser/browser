use adblock::content_blocking::{
    CbLoadType, CbResourceType, CbRule, CbRuleEquivalent, CbTrigger, CbType,
};
use adblock::lists::{ParsedLine, parse_filter};
use adblock::request::Request;
use adblock::{Engine, FilterSet};
use serde::Serialize;
use std::borrow::Cow;
use std::collections::{BTreeMap, BTreeSet, HashMap, HashSet};
use std::ffi::{CString, c_char, c_void};
use std::ops::BitOr;
use std::panic::{self, AssertUnwindSafe};
use std::{iter, ptr, slice, str};

/// Borrowed UTF-8.
#[repr(C)]
pub struct XenonText {
    bytes: *const u8,
    length: usize,
}

/// # Safety
/// For a representable size, a non-null pointer must name a readable, aligned array for 'a.
unsafe fn checked_slice<'a, T>(data: *const T, count: usize) -> Option<&'a [T]> {
    // The bound is on bytes, including when the caller supplies a count of XenonText.
    std::alloc::Layout::array::<T>(count).ok()?;
    if data.is_null() {
        return Some(&[]);
    }
    Some(unsafe { slice::from_raw_parts(data, count) })
}

impl XenonText {
    /// # Safety
    /// Bytes that are not null must stay readable for `length` bytes while the result is in use.
    unsafe fn read(&self) -> Option<&str> {
        str::from_utf8(unsafe { checked_slice(self.bytes, self.length)? }).ok()
    }
}

#[repr(C)]
pub struct XenonRuleLists {
    owners: *const usize,
    owner_count: usize,
    lists: *const XenonText,
    list_count: usize,
    exception_sources: *const usize,
    exception_source_count: usize,
    skipped: usize,
    failed: bool,
    exceptions_truncated: bool,
}

// WebKit now distinguishes fetch, ping and websocket loads, and can scope a
// document rule to child frames without exempting first-party frames.
const SUBRESOURCES: [&str; 10] = [
    "image",
    "style-sheet",
    "script",
    "font",
    "media",
    "svg-document",
    "ping",
    "fetch",
    "websocket",
    "other",
];

#[derive(Serialize)]
struct Rule {
    action: Action,
    trigger: Trigger,
}

#[derive(Serialize)]
struct Action {
    #[serde(skip_serializing_if = "Option::is_none")]
    selector: Option<String>,
    #[serde(rename = "type")]
    typ: CbType,
}

#[derive(Serialize)]
#[serde(rename_all = "kebab-case")]
struct Trigger {
    #[serde(skip_serializing_if = "Option::is_none")]
    if_domain: Option<Vec<String>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    if_top_url: Option<Vec<String>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    load_context: Option<[&'static str; 1]>,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    load_type: Vec<CbLoadType>,
    #[serde(skip_serializing_if = "Option::is_none")]
    resource_type: Option<Vec<&'static str>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    unless_domain: Option<Vec<String>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    unless_top_url: Option<Vec<String>>,
    url_filter: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    url_filter_is_case_sensitive: Option<bool>,
}

fn resource_name(kind: &CbResourceType) -> &'static str {
    match kind {
        CbResourceType::Document => "document",
        CbResourceType::Image => "image",
        CbResourceType::StyleSheet => "style-sheet",
        CbResourceType::Script => "script",
        CbResourceType::Font => "font",
        CbResourceType::Raw => "fetch",
        CbResourceType::SvgDocument => "svg-document",
        CbResourceType::Media => "media",
        CbResourceType::Popup => "popup",
    }
}

fn webkit_rule(mut rule: CbRule, source: &str, excluded: &[&str]) -> Rule {
    let trigger = &mut rule.trigger;
    if rule.action.typ == CbType::CssDisplayNone {
        // A bare domain in a WebKit cosmetic trigger misses its subdomains.
        for name in trigger
            .if_domain
            .iter_mut()
            .chain(&mut trigger.unless_domain)
            .flatten()
        {
            if !name.starts_with('*') {
                name.insert(0, '*');
            }
        }
        if let Some(selector) = &mut rule.action.selector
            && let Some(compound) = selector.strip_suffix(" ~ *")
            // `:has` cannot nest. Leaving any other unusual selector alone is only slower.
            && !compound.contains([' ', '\t', ',', '>', '+', '~'])
            && !compound.contains(":has")
        {
            // WebKit walks back through every earlier sibling to test `X ~ *`. Asking whether the
            // parent holds an `X` first fails at once on almost every page. The one place this
            // no longer matches is directly under a shadow root, which has no parent element.
            *selector = format!(":is(:has(> {compound}) > *):is({selector})");
        }
    } else {
        // Brave escapes internal separators as literal carets and drops the
        // final one. A path can also end where the last separator would match.
        const SEPARATOR: &str = "[^a-zA-Z0-9_.%-]";
        let pattern = split_options(source).0.trim_start_matches("@@");
        let url = &mut trigger.url_filter;
        *url = url.replacen(r"^[^:]+:(//)?", "^[a-z-]+://", 1);
        if url.contains(r"\^") {
            *url = url.replace(r"\^", SEPARATOR);
        }
        if pattern.ends_with('^') {
            if pattern.starts_with("||") && !pattern.contains('/') {
                url.push_str(SEPARATOR);
            } else {
                url.push_str(&format!("({SEPARATOR}.*)?$"));
            }
        }
    }
    // Naming every field makes one that adblock-rust adds stop the build, not vanish from the rule.
    let CbTrigger {
        url_filter,
        url_filter_is_case_sensitive,
        if_domain,
        unless_domain,
        resource_type,
        load_type,
        if_top_url,
        unless_top_url,
    } = rule.trigger;
    let mut load_context = None;
    let resource_type = if !excluded.is_empty() {
        let kinds = SUBRESOURCES.into_iter();
        Some(kinds.filter(|kind| !excluded.contains(kind)).collect())
    } else if let Some(types) = resource_type {
        let mut names: Vec<_> = types.iter().map(resource_name).collect();
        names.sort_unstable();
        if names == ["document"] {
            load_context = Some(["child-frame"]);
        }
        Some(names)
    } else if rule.action.typ == CbType::Block {
        Some(SUBRESOURCES.to_vec())
    } else if rule.action.typ == CbType::CssDisplayNone && if_domain.is_some() {
        // Without a type, WebKit checks every site's hides again for each image and script. Documents
        // include frames. Hides for all sites keep every type, or they miss blank frames.
        Some(vec!["document"])
    } else {
        None
    };
    Rule {
        action: Action {
            selector: rule.action.selector,
            typ: rule.action.typ,
        },
        trigger: Trigger {
            if_domain,
            if_top_url,
            load_context,
            load_type,
            resource_type,
            unless_domain,
            unless_top_url,
            url_filter,
            url_filter_is_case_sensitive,
        },
    }
}

fn write_rule(buffer: &mut Vec<u8>, rule: &Rule) {
    serde_json::to_writer(buffer, rule).expect("a rule is always valid JSON");
}

/// A network filter's address and its options. An address can hold a `$` of its own.
fn split_options(source: &str) -> (&str, &str) {
    source.rsplit_once('$').unwrap_or((source, ""))
}

// Only expand a pure exclusion. With an explicit positive type, Brave's
// selection is authoritative (e.g. image,~script must stay image-only).
fn excluded_resources(source: &str) -> Vec<&str> {
    let mut excluded = Vec::new();
    for option in split_options(source).1.split(',') {
        if option.contains('=')
            || matches!(
                option.trim_start_matches('~'),
                "1p" | "3p" | "first-party" | "third-party" | "match-case" | "important"
            )
        {
            continue;
        }
        match option.strip_prefix('~') {
            Some(kind) if SUBRESOURCES.contains(&kind) => excluded.push(kind),
            _ => return Vec::new(),
        }
    }
    excluded
}

// Brave drops a site it cannot express, such as `shop.*` or a regex, and keeps the rest of the
// filter. With no named site left, the rule would reach every site the filter does not exclude.
fn loses_site(rule: &CbRule, source: &str) -> bool {
    let trigger = &rule.trigger;
    if trigger.if_domain.is_some() {
        return false;
    }
    let listed = if rule.action.typ == CbType::CssDisplayNone {
        source.split('#').next().unwrap_or_default().split(',')
    } else {
        let sites = split_options(source)
            .1
            .split_once("domain=")
            .map_or("", |parts| parts.1);
        sites.split(',').next().unwrap_or_default().split('|')
    };
    listed.filter(|site| !site.is_empty()).count() != trigger.unless_domain.iter().flatten().count()
}

/// WebKit's rules for the filter on `line`, which has no space around it. None when it has none.
fn rules(line: &str, cancelled: &HashSet<u64>) -> Option<Vec<Rule>> {
    // Do not turn procedural syntax into CSS.
    if line.len() < 3 || !line.is_ascii() || line.contains("#?#") {
        return None;
    }
    let filter = parse_filter(line, true, Default::default()).ok()?;
    if let ParsedLine::Network(filter) = &filter
        && (filter.is_badfilter() || !cancelled.is_empty() && cancelled.contains(&filter.get_id()))
    {
        return None;
    }
    let mut rules: Vec<CbRule> = CbRuleEquivalent::try_from(filter)
        .ok()?
        .into_iter()
        .collect();
    // WebKit has no empty resource type or entity-domain wildcard.
    if rules.iter().any(|r| {
        let t = &r.trigger;
        loses_site(r, line)
            || t.resource_type
                .as_ref()
                .is_some_and(|types| types.is_empty())
            || t.if_domain
                .iter()
                .chain(&t.unless_domain)
                .flatten()
                .any(|name| name.ends_with(".*"))
    }) {
        return None;
    }

    let excluded = excluded_resources(line);
    if !excluded.is_empty() {
        // A negative-only list covers subresources. Discard the additional
        // document trigger Brave uses to approximate frame handling.
        rules.truncate(1);
    }
    let mut made = Vec::with_capacity(rules.len());
    for mut rule in rules {
        // A party-specific mixed rule needs separate frame scoping.
        if let Some(types) = &mut rule.trigger.resource_type
            && types.len() > 1
            && types.remove(&CbResourceType::Document)
            && excluded.is_empty()
        {
            let mut frame = rule.clone();
            frame.trigger.resource_type = Some([CbResourceType::Document].into());
            made.push(webkit_rule(frame, line, &[]));
        }
        made.push(webkit_rule(rule, line, &excluded));
    }
    Some(made)
}

/// The filters that a `badfilter` among `lines` cancels, before or after its own line.
fn cancelled<'a>(lines: impl Iterator<Item = &'a str>) -> HashSet<u64> {
    lines
        .filter(|line| line.contains("badfilter"))
        .filter_map(|line| match parse_filter(line, true, Default::default()) {
            Ok(ParsedLine::Network(filter)) if filter.is_badfilter() => Some(filter.get_id()),
            _ => None,
        })
        .collect()
}

/// Whether `site` is `parent` or one of its subdomains. WebKit's names may start with a `*`.
fn within(site: &str, parent: &str) -> bool {
    let [site, parent] = [site, parent].map(|name| name.trim_start_matches('*'));
    let rest = site.strip_suffix(parent);
    rest.is_some_and(|rest| rest.is_empty() || rest.ends_with('.'))
}

fn related(a: &str, b: &str) -> bool {
    within(a, b) || within(b, a)
}

/// The addresses, loads and pages a network rule can match.
struct Reach<'a> {
    /// The host of a `||` pattern that names it whole, and the fixed text right after it.
    address: Option<(&'a str, &'a str)>,
    kinds: u16,
    parties: u8,
    /// The only sites it works on. Empty for every site.
    sites: Cow<'a, [String]>,
}

impl<'a> Reach<'a> {
    fn new(line: &'a str, trigger: &Trigger, sites: Cow<'a, [String]>) -> Self {
        let kind = |name: &&str| {
            let index = SUBRESOURCES.iter().position(|kind| kind == name);
            1 << index.unwrap_or(SUBRESOURCES.len())
        };
        let kinds = trigger.resource_type.as_ref();
        let party = |load: &CbLoadType| match load {
            CbLoadType::FirstParty => 1,
            CbLoadType::ThirdParty => 2,
        };
        Self {
            address: Self::address(line),
            kinds: kinds.map_or(u16::MAX, |names| {
                names.iter().map(kind).fold(0, BitOr::bitor)
            }),
            parties: match &trigger.load_type[..] {
                [] => u8::MAX,
                loads => loads.iter().map(party).fold(0, BitOr::bitor),
            },
            sites,
        }
    }

    fn address(line: &'a str) -> Option<(&'a str, &'a str)> {
        let pattern = split_options(line).0.trim_start_matches("@@");
        let pattern = pattern.strip_prefix("||")?;
        let in_host = |c: char| c.is_ascii_lowercase() || c.is_ascii_digit() || "-._".contains(c);
        // Any other character leaves the end of the host open, or needs folding.
        let (host, rest) = pattern.split_at(pattern.find(|c| !in_host(c))?);
        let fixed = rest.split(['*', '^', '|']).next()?;
        (!host.is_empty() && rest.starts_with(['/', '^', ':'])).then_some((host, fixed))
    }

    /// False only when no request can match both.
    fn meets(&self, other: &Reach) -> bool {
        let addresses = match (self.address, other.address) {
            (Some((host, path)), Some((other_host, other_path))) => {
                let shared = path.len().min(other_path.len());
                path.as_bytes()[..shared].eq_ignore_ascii_case(&other_path.as_bytes()[..shared])
                    && related(host, other_host)
            }
            _ => true,
        };
        self.kinds & other.kinds != 0
            && self.parties & other.parties != 0
            && addresses
            && (self.sites.is_empty()
                || other.sites.is_empty()
                || self
                    .sites
                    .iter()
                    .any(|a| other.sites.iter().any(|b| related(a, b))))
    }
}

struct Exception<'a> {
    /// Its JSON after a comma, ready to end a list of blocks.
    rule: Vec<u8>,
    reach: Reach<'a>,
    sources: &'a [usize],
}

/// The exceptions of every source, which undo the blocks and hides of all of them.
#[derive(Default)]
struct Exceptions<'a> {
    rules: Vec<Exception<'a>>,
    /// Those that name a host, by that host and by each of its parents.
    at: HashMap<&'a str, Vec<usize>>,
    under: HashMap<&'a str, Vec<usize>>,
    /// The rest.
    anywhere: Vec<usize>,
    /// The sites on which not to hide a selector, and the sources that say so.
    hides: HashMap<&'a str, Vec<(&'a str, &'a [usize])>>,
}

fn parents(host: &str) -> impl Iterator<Item = &str> {
    iter::successors(Some(host), |host| Some(host.split_once('.')?.1)).skip(1)
}

impl<'a> Exceptions<'a> {
    fn new(filters: &[&'a str], owners: &'a HashMap<&'a str, Vec<usize>>) -> Self {
        let mut exceptions = Self::default();
        let cancelled = cancelled(filters.iter().copied());
        for &line in filters {
            let sources = &owners[line][..];
            if !line.starts_with("@@") {
                if let Some((sites, selector)) = line.split_once("#@#") {
                    let hides = exceptions.hides.entry(selector.trim()).or_default();
                    hides.push((sites, sources));
                }
                continue;
            }
            // A malformed downloaded list must never unwind through Swift.
            let made = panic::catch_unwind(|| rules(line, &cancelled));
            for mut rule in made.ok().flatten().unwrap_or_default() {
                let mut json = vec![b','];
                write_rule(&mut json, &rule);
                let sites = rule.trigger.if_domain.take().unwrap_or_default();
                let reach = Reach::new(line, &rule.trigger, sites.into());
                let index = exceptions.rules.len();
                if let Some((host, _)) = reach.address {
                    exceptions.at.entry(host).or_default().push(index);
                    for parent in parents(host) {
                        exceptions.under.entry(parent).or_default().push(index);
                    }
                } else {
                    exceptions.anywhere.push(index);
                }
                exceptions.rules.push(Exception {
                    rule: json,
                    reach,
                    sources,
                });
            }
        }
        exceptions
    }

    /// The exceptions that can match a request that `block` matches, without those already in `held`.
    fn meeting(&self, block: &Reach, held: &[bool]) -> Vec<usize> {
        let meets = |index: &usize| !held[*index] && self.rules[*index].reach.meets(block);
        let Some((host, _)) = block.address else {
            return (0..self.rules.len()).filter(meets).collect();
        };
        let at = iter::once(host).chain(parents(host));
        let near = at
            .filter_map(|host| self.at.get(host))
            .chain(self.under.get(host));
        let near = near.chain([&self.anywhere]).flatten();
        near.copied().filter(meets).collect()
    }

    /// Keeps the hide on `line` off the sites that need it gone. False when WebKit cannot, or no
    /// site is left. Adds the sources of the exceptions it applies to `used`.
    fn spare(&self, rule: &mut Rule, line: &str, used: &mut BTreeSet<usize>) -> bool {
        let selector = line.split_once("##").map_or("", |parts| parts.1.trim());
        for (sites, sources) in self.hides.get(selector).into_iter().flatten() {
            // Without its ~ sites an exception reaches further than it asked, never less far.
            let sites = sites.split(',').map(str::trim);
            let mut sites = sites
                .filter(|site| !site.is_empty() && !site.starts_with('~'))
                .peekable();
            if sites.peek().is_none() {
                used.extend(*sources);
                return false;
            }
            for site in sites {
                let entity = site.strip_suffix(".*");
                let nameable = entity.is_none() && site.is_ascii() && !site.starts_with('/');
                if let Some(names) = &mut rule.trigger.if_domain {
                    let count = names.len();
                    // WebKit has no way to hide on a site but not on one of its subdomains.
                    names.retain(|name| !match entity {
                        Some(entity) => name.replacen('*', ".", 1).contains(&format!(".{entity}.")),
                        None => !nameable || related(name, site),
                    });
                    if names.len() < count {
                        used.extend(*sources);
                    }
                    if names.is_empty() {
                        return false;
                    }
                } else {
                    used.extend(*sources);
                    if !nameable {
                        return false;
                    }
                    let name = format!("*{}", site.to_ascii_lowercase());
                    let names = rule.trigger.unless_domain.get_or_insert_default();
                    if !names.iter().any(|known| within(&name, known)) {
                        names.push(name);
                    }
                }
            }
        }
        true
    }
}

/// JSON arrays of at most `limit` rules each. A list ends with every exception that can undo one of
/// its blocks, because WebKit applies an exception only to the rules before it in the same list.
/// Important blocks follow, so no exception undoes them.
#[derive(Default)]
struct Lists {
    limit: usize,
    /// The rules in the open list, without its exceptions.
    rules: usize,
    ending: Vec<usize>,
    /// The JSON of the open list's important blocks, each after a comma.
    important: Vec<u8>,
    /// For every exception, whether the open list ends with it.
    held: Vec<bool>,
    lists: Vec<Vec<u8>>,
    /// The sources of every exception the lists apply.
    exception_sources: BTreeSet<usize>,
}

impl Lists {
    /// Without a `reach`, no exception applies to the rule. False when a list has no room for the
    /// rule with its exceptions.
    fn add(&mut self, rule: &Rule, reach: Option<Reach>, exceptions: &Exceptions) -> bool {
        // Rules of the maintained lists take about 200 bytes each, so a full list hardly ever moves.
        // Groups reuse a buffer of the same size, which keeps the peak lower than a closer fit.
        const RULE_BYTES: usize = 256;
        let find = |held: &[bool]| {
            let block = reach.as_ref();
            block.map_or_else(Vec::new, |block| exceptions.meeting(block, held))
        };
        self.held.resize(exceptions.rules.len(), false);
        let mut met = find(&self.held);
        if self.rules + self.ending.len() + met.len() + 1 > self.limit {
            met = find(&vec![false; self.held.len()]);
            if met.len() + 1 > self.limit {
                return false;
            }
            self.close(exceptions);
        }
        if self.rules == 0 {
            self.lists
                .push(Vec::with_capacity(self.limit.min(50_000) * RULE_BYTES));
        }
        self.rules += 1;
        met.iter().for_each(|index| self.held[*index] = true);
        self.ending.append(&mut met);
        if reach.is_none() && rule.action.typ == CbType::Block {
            self.important.push(b',');
            write_rule(&mut self.important, rule);
            return true;
        }
        let list = self.lists.last_mut().expect("a list is open");
        list.push(if list.is_empty() { b'[' } else { b',' });
        write_rule(list, rule);
        true
    }

    fn close(&mut self, exceptions: &Exceptions) {
        if self.rules == 0 {
            return;
        }
        let list = self.lists.last_mut().expect("a list is open");
        self.ending.sort_unstable();
        for index in self.ending.drain(..) {
            let exception = &exceptions.rules[index];
            list.extend_from_slice(&exception.rule);
            self.exception_sources.extend(exception.sources);
            self.held[index] = false;
        }
        if list.is_empty() {
            self.important[0] = b'[';
        }
        list.append(&mut self.important);
        list.push(b']');
        self.rules = 0;
    }
}

/// The rules of the filters that the same sources declare.
struct Converted {
    /// The lists of blocks, then of hides.
    lists: Vec<Vec<u8>>,
    exception_sources: Vec<usize>,
    /// The number of filters left out.
    skipped: usize,
}

fn convert(filters: &[&str], exceptions: &Exceptions, limit: usize) -> Converted {
    let [mut blocks, mut hides] = [(); 2].map(|_| Lists {
        limit,
        ..Default::default()
    });
    let cancelled = cancelled(filters.iter().copied());
    let mut add = |line: &str| {
        let Some(made) = rules(line, &cancelled) else {
            return false;
        };
        let mut added = true;
        for mut rule in made {
            added &= if rule.action.typ == CbType::CssDisplayNone {
                exceptions.spare(&mut rule, line, &mut hides.exception_sources)
                    && hides.add(&rule, None, exceptions)
            } else {
                let sites = rule.trigger.if_domain.as_deref().unwrap_or_default();
                let important = split_options(line).1.split(',').any(|o| o == "important");
                let reach = (!important).then(|| Reach::new(line, &rule.trigger, sites.into()));
                blocks.add(&rule, reach, exceptions)
            };
        }
        added
    };
    // A block that names no host needs almost every exception. Keep those blocks in as few lists
    // as possible.
    let (hosts, others): (Vec<&str>, Vec<&str>) = filters
        .iter()
        .partition(|line| Reach::address(line).is_some());
    let skipped = others
        .iter()
        .chain(&hosts)
        .filter(|line| !add(line))
        .count();
    blocks.close(exceptions);
    hides.close(exceptions);
    let mut lists = blocks.lists;
    lists.append(&mut hides.lists);
    let sources = blocks.exception_sources.union(&hides.exception_sources);
    Converted {
        lists,
        exception_sources: sources.copied().collect(),
        skipped,
    }
}

/// Filters by the sources that declare them, each filter once and in the order of its first source.
#[derive(Default)]
struct Shared<'a> {
    // Block and hide filters, and the number of exceptions over budget.
    groups: BTreeMap<Vec<usize>, (Vec<&'a str>, usize)>,
    /// The sources of each filter.
    owners: HashMap<&'a str, Vec<usize>>,
    exceptions: Vec<&'a str>,
}

// The characters that end a line in Swift.
const LINE_ENDS: [char; 7] = [
    '\n', '\r', '\u{b}', '\u{c}', '\u{85}', '\u{2028}', '\u{2029}',
];

impl<'a> Shared<'a> {
    fn new(sources: &[&'a str]) -> Self {
        #[cfg(test)]
        assert_ne!(sources.first(), Some(&"! force setup panic"), "setup panic");
        const MAX_EXCEPTIONS: usize = 200_000;
        let mut shared = Self::default();
        let mut filters = Vec::new();
        for (index, source) in sources.iter().enumerate() {
            let mut skipped = 0;
            for filter in source.split(LINE_ENDS).map(str::trim) {
                if filter.is_empty() || filter.starts_with(['!', '[']) {
                    continue;
                }
                let exception = filter.starts_with("@@") || filter.contains("#@#");
                // Don't retain rejected lines in the ownership index either. A duplicate
                // of an admitted exception still contributes its source.
                if exception
                    && shared.exceptions.len() == MAX_EXCEPTIONS
                    && !shared.owners.contains_key(filter)
                {
                    skipped += 1;
                    continue;
                }
                let owners = shared.owners.entry(filter).or_default();
                if owners.last() == Some(&index) {
                    continue;
                }
                if owners.is_empty() {
                    if exception {
                        shared.exceptions.push(filter);
                    } else {
                        filters.push(filter);
                    }
                }
                owners.push(index);
            }
            if skipped > 0 {
                shared.groups.insert(vec![index], (Vec::new(), skipped));
            }
        }
        for filter in filters {
            let owners = &shared.owners[filter];
            match shared.groups.get_mut(owners) {
                Some((group, _)) => group.push(filter),
                None => drop(shared.groups.insert(owners.clone(), (vec![filter], 0))),
            }
        }
        shared
    }
}

/// # Safety
/// `sources` must hold `count` texts, all readable through this call. `receive` must not keep what
/// it is given.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn xenon_convert_filters(
    sources: *const XenonText,
    count: usize,
    limit: usize,
    context: *mut c_void,
    receive: extern "C" fn(*mut c_void, XenonRuleLists),
) {
    if sources.is_null() {
        return;
    }
    const MAX_BYTES: usize = 64 * 1024 * 1024;
    // Keep streaming one group at a time, but invalidate the whole result if even setup panics.
    let result = panic::catch_unwind(|| {
        let sources = unsafe { checked_slice(sources, count)? };
        let total = sources
            .iter()
            .filter(|text| !text.bytes.is_null())
            .fold(0usize, |sum, text| sum.saturating_add(text.length));
        if total > MAX_BYTES {
            return Some(false);
        }
        let texts: Option<Vec<_>> = sources.iter().map(|text| unsafe { text.read() }).collect();
        let texts = texts?;
        let shared = Shared::new(&texts);
        let exceptions = Exceptions::new(&shared.exceptions, &shared.owners);
        for (owners, (filters, skipped)) in &shared.groups {
            let made = convert(filters, &exceptions, limit);
            let lists: Vec<_> = made
                .lists
                .iter()
                .map(|list| XenonText {
                    bytes: list.as_ptr(),
                    length: list.len(),
                })
                .collect();
            receive(
                context,
                XenonRuleLists {
                    owners: owners.as_ptr(),
                    owner_count: owners.len(),
                    lists: lists.as_ptr(),
                    list_count: lists.len(),
                    exception_sources: made.exception_sources.as_ptr(),
                    exception_source_count: made.exception_sources.len(),
                    skipped: made.skipped + skipped,
                    failed: false,
                    exceptions_truncated: *skipped > 0,
                },
            );
        }
        Some(true)
    });
    // Invalid slices and non-UTF-8 input retain the existing no-callback contract.
    if matches!(result, Ok(Some(false)) | Err(_)) {
        let Some(inputs) = (unsafe { checked_slice(sources, count) }) else {
            return;
        };
        let owners: Vec<_> = (0..count).collect();
        let mut skipped = 0usize;
        for input in inputs {
            let Some(text) = (unsafe { input.read() }) else {
                return;
            };
            // Count CRLF as one line ending, as Swift does.
            let lines = text.split_terminator(LINE_ENDS).count() - text.matches("\r\n").count();
            skipped = skipped.saturating_add(lines);
        }
        receive(
            context,
            XenonRuleLists {
                owners: owners.as_ptr(),
                owner_count: owners.len(),
                lists: [].as_ptr(),
                list_count: 0,
                exception_sources: [].as_ptr(),
                exception_source_count: 0,
                skipped,
                failed: true,
                exceptions_truncated: false,
            },
        );
    }
}

/// A list's `removeparam` rules and its exceptions, which adblock-rust refuses to parse.
pub struct XenonLinkRules {
    rules: Engine,
    exceptions: Engine,
}

const _: () = {
    const fn shared<T: Send + Sync>() {}
    shared::<XenonLinkRules>();
};

fn engine(list: String) -> Engine {
    let mut set = FilterSet::new(false);
    set.add_filter_list(list, Default::default());
    Engine::new_with_filter_set(set)
}

fn link_rules(text: &str) -> Option<XenonLinkRules> {
    let (mut rules, mut exceptions) = (String::new(), String::new());
    for line in text.lines().map(str::trim) {
        let (rule, target, exempt) = match line.strip_prefix("@@") {
            Some(rule) => (rule, &mut exceptions, true),
            None => (line, &mut rules, false),
        };
        let (pattern, options) = split_options(rule);
        let mut actions = options
            .split(',')
            .filter(|option| *option == "removeparam" || option.starts_with("removeparam="));
        let Some(action) = actions.next() else {
            continue;
        };
        if actions.next().is_some() || rule.starts_with("@@") {
            continue;
        }

        // adblock-rust rejects @@ with removeparam. Validate the rule we actually load:
        // a named exception removes that name in the exception engine, a bare one matches the page.
        let page = exempt && action == "removeparam";
        let rule = if page {
            let options = options.split(',').map(|option| match option {
                "removeparam" => "document",
                _ => option,
            });
            Cow::Owned(format!(
                "{pattern}${}",
                options.collect::<Vec<_>>().join(",")
            ))
        } else {
            Cow::Borrowed(rule)
        };
        let Ok(ParsedLine::Network(filter)) = parse_filter(&rule, false, Default::default()) else {
            continue;
        };
        if filter.is_removeparam() || (page && !filter.is_redirect()) {
            target.push_str(&rule);
            target.push('\n');
        }
    }
    (!rules.is_empty()).then(|| XenonLinkRules {
        rules: engine(rules),
        exceptions: engine(exceptions),
    })
}

/// Only the exception engine can exempt the whole page.
fn parameters(rules: &XenonLinkRules, url: &str, exempt: bool) -> Option<String> {
    let engine = if exempt {
        &rules.exceptions
    } else {
        &rules.rules
    };
    let result = engine.check_network_request(&Request::new(url, url, "document", "GET").ok()?);
    if exempt && result.filter.is_some() {
        return Some("*".to_owned());
    }
    Some(removed_parameters(url, &result.rewritten_url?))
}

/// Report each name once, even when the rewrite keeps another occurrence of it.
fn removed_parameters(url: &str, rewritten: &str) -> String {
    fn names(url: &str) -> HashMap<&str, usize> {
        let url = url.split('#').next().unwrap_or_default();
        let query = url.split_once('?').map_or("", |parts| parts.1);
        let mut counts = HashMap::new();
        for field in query.split('&') {
            if let Some((name, value)) = field.split_once('=')
                && !value.is_empty()
            {
                *counts.entry(name).or_default() += 1;
            }
        }
        counts
    }
    let kept = names(rewritten);
    names(url)
        .into_iter()
        .filter_map(|(name, count)| (count > *kept.get(name).unwrap_or(&0)).then_some(name))
        .collect::<Vec<_>>()
        .join("\n")
}

/// Null when the text has no usable `removeparam` rule.
///
/// # Safety
/// The input must remain readable for `length` bytes through this call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn xenon_link_rules(text: *const u8, length: usize) -> *mut XenonLinkRules {
    if text.is_null() {
        return ptr::null_mut();
    }
    panic::catch_unwind(|| {
        let bytes = unsafe { checked_slice(text, length)? };
        link_rules(str::from_utf8(bytes).ok()?)
    })
    .ok()
    .flatten()
    .map_or(ptr::null_mut(), |rules| Box::into_raw(Box::new(rules)))
}

/// # Safety
/// `rules` must come from xenon_link_rules and `url` must remain readable for `length` bytes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn xenon_link_parameters(
    rules: *const XenonLinkRules,
    url: *const u8,
    length: usize,
    exempt: bool,
) -> *mut c_char {
    if rules.is_null() || url.is_null() {
        return ptr::null_mut();
    }
    panic::catch_unwind(AssertUnwindSafe(|| {
        let rules = unsafe { &*rules };
        let url = str::from_utf8(unsafe { checked_slice(url, length)? }).ok()?;
        CString::new(parameters(rules, url, exempt)?).ok()
    }))
    .ok()
    .flatten()
    .map_or(ptr::null_mut(), CString::into_raw)
}

/// # Safety
/// Pass a result of xenon_link_parameters at most once.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn xenon_free_parameters(names: *mut c_char) {
    if !names.is_null() {
        drop(unsafe { CString::from_raw(names) });
    }
}

/// # Safety
/// Pass a result of xenon_link_rules at most once, with no call still using it.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn xenon_free_link_rules(rules: *mut XenonLinkRules) {
    if !rules.is_null() {
        drop(unsafe { Box::from_raw(rules) });
    }
}

// What the filters become is checked through Swift in FilterListTests and PrivacyTests. These tests
// hold what Swift cannot see: hostile input, what each null means, and who frees the memory.
#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::Value;
    use std::alloc::{GlobalAlloc, Layout, System};
    use std::cell::Cell;
    use std::ffi::CStr;

    /// Counts the bytes this thread holds, so a result that is not fully freed shows up, and how
    /// often it asked for memory.
    struct Counting;

    thread_local! {
        static HELD: Cell<isize> = const { Cell::new(0) };
        static REQUESTS: Cell<usize> = const { Cell::new(0) };
    }

    unsafe impl GlobalAlloc for Counting {
        unsafe fn alloc(&self, layout: Layout) -> *mut u8 {
            HELD.set(HELD.get() + layout.size() as isize);
            REQUESTS.set(REQUESTS.get() + 1);
            unsafe { System.alloc(layout) }
        }

        unsafe fn dealloc(&self, block: *mut u8, layout: Layout) {
            HELD.set(HELD.get() - layout.size() as isize);
            unsafe { System.dealloc(block, layout) }
        }
    }

    #[global_allocator]
    static ALLOCATOR: Counting = Counting;

    const INVALID_UTF8: &[u8] = b"||ads.example^\n$removeparam=clid\n\xff";

    fn text(string: *const c_char) -> Option<String> {
        let string = (!string.is_null()).then(|| unsafe { CStr::from_ptr(string) })?;
        Some(string.to_str().unwrap().to_owned())
    }

    /// The sources, JSON lists and number of skipped lines of one group.
    type Converted = (Vec<usize>, Vec<String>, usize);

    extern "C" fn receive(groups: *mut c_void, group: XenonRuleLists) {
        let owners = unsafe { slice::from_raw_parts(group.owners, group.owner_count) };
        let lists = unsafe { slice::from_raw_parts(group.lists, group.list_count) };
        let lists = lists
            .iter()
            .map(|list| unsafe { list.read() }.unwrap().to_owned());
        let groups = unsafe { &mut *groups.cast::<Vec<Converted>>() };
        groups.push((owners.to_vec(), lists.collect(), group.skipped));
    }

    fn converted(list: &[u8]) -> Vec<Converted> {
        convert_sources(&[list])
    }

    fn convert_sources(inputs: &[&[u8]]) -> Vec<Converted> {
        let sources: Vec<_> = inputs
            .iter()
            .map(|list| XenonText {
                bytes: list.as_ptr(),
                length: list.len(),
            })
            .collect();
        let mut groups = Vec::<Converted>::new();
        unsafe {
            xenon_convert_filters(
                sources.as_ptr(),
                sources.len(),
                50_000,
                (&raw mut groups).cast(),
                receive,
            )
        };
        groups
    }

    #[test]
    fn setup_panic_reports_every_source_without_rules() {
        let groups = convert_sources(&[b"! force setup panic", b"||ads.example^\r\n##.ad\n"]);
        assert_eq!(groups, [(vec![0, 1], vec![], 3)]);
    }

    #[test]
    fn oversized_slices_are_refused_before_reading() {
        let length = isize::MAX as usize + 1;
        let mut source = XenonText {
            bytes: ptr::null(),
            length,
        };
        assert_eq!(unsafe { source.read() }, None);
        source.bytes = b"x".as_ptr();
        assert_eq!(unsafe { source.read() }, None);
        let mut groups = Vec::<Converted>::new();
        let count = length / size_of::<XenonText>();
        unsafe { xenon_convert_filters(&source, count, 1, (&raw mut groups).cast(), receive) };
        assert!(groups.is_empty());
        assert!(unsafe { xenon_link_rules(source.bytes, length) }.is_null());
        with_link_rules("$removeparam=clid", |rules| {
            assert!(unsafe { xenon_link_parameters(rules, source.bytes, length, false) }.is_null());
        });
    }

    #[test]
    fn conversion_limits_exceptions_across_sources() {
        let mut list = String::new();
        for n in 0..200_000 {
            list += &format!("news.example#@#.ad{n}\n");
        }
        let mut blocks = "@@/after-limit.png$image\n".to_owned();
        for n in 0..100 {
            blocks += &format!("/ad{n}.png$image\n");
        }
        let groups = convert_sources(&[list.as_bytes(), blocks.as_bytes()]);
        assert_eq!(groups.len(), 1);
        let (owners, lists, skipped) = &groups[0];
        assert_eq!((owners.as_slice(), *skipped), (&[1][..], 1));
        assert_eq!(lists[0].matches("\"block\"").count(), 100);
        assert!(!lists[0].contains("after-limit"));
    }

    #[test]
    fn conversion_limits_total_bytes_across_sources() {
        let mut comment = vec![b'x'; 8 * 1024 * 1024];
        comment[0] = b'!';
        let mut sources = vec![comment.as_slice(); 8];
        sources.push(b"||ads.example^");
        assert_eq!(convert_sources(&sources), [((0..9).collect(), vec![], 9)]);
    }

    /// The type and address pattern of each rule in `list`, and the number of skipped lines.
    fn rules(list: &str) -> (Vec<(String, String)>, usize) {
        let [(_, lists, skipped)] = &converted(list.as_bytes())[..] else {
            panic!("one source makes one group")
        };
        let lists = lists.iter().flat_map(|list| {
            let list: Vec<Value> = serde_json::from_str(list).unwrap();
            list
        });
        let rule = |rule: Value| {
            let text = |value: &Value| value.as_str().unwrap().to_owned();
            (
                text(&rule["action"]["type"]),
                text(&rule["trigger"]["url-filter"]),
            )
        };
        (lists.map(rule).collect(), *skipped)
    }

    fn with_link_rules<T>(list: &str, body: impl FnOnce(*const XenonLinkRules) -> T) -> T {
        let rules = unsafe { xenon_link_rules(list.as_ptr(), list.len()) };
        assert!(!rules.is_null());
        let result = body(rules);
        unsafe { xenon_free_link_rules(rules) };
        result
    }

    fn removed(rules: *const XenonLinkRules, url: &[u8], exempt: bool) -> Option<String> {
        let names = unsafe { xenon_link_parameters(rules, url.as_ptr(), url.len(), exempt) };
        let copy = text(names);
        unsafe { xenon_free_parameters(names) };
        copy
    }

    #[test]
    fn null_input_is_never_read_and_null_results_can_be_freed() {
        // The length is a lie on purpose: reading even one byte would crash.
        let mut groups = Vec::<Converted>::new();
        let context = (&raw mut groups).cast();
        unsafe { xenon_convert_filters(ptr::null(), 8, 9, context, receive) };
        let source = XenonText {
            bytes: ptr::null(),
            length: 8,
        };
        unsafe { xenon_convert_filters(&source, 1, 9, context, receive) };
        assert_eq!(groups, []);

        let links = unsafe { xenon_link_rules(ptr::null(), 8) };
        assert!(links.is_null());
        unsafe { xenon_free_link_rules(links) };

        assert_eq!(
            removed(ptr::null(), b"https://a.example/?clid=1", false),
            None
        );
        with_link_rules("$removeparam=clid", |rules| {
            let names = unsafe { xenon_link_parameters(rules, ptr::null(), 8, false) };
            assert!(names.is_null());
            unsafe { xenon_free_parameters(names) };
        });
    }

    #[test]
    fn invalid_utf8_refuses_the_whole_input() {
        assert_eq!(converted(INVALID_UTF8), []);
        assert!(unsafe { xenon_link_rules(INVALID_UTF8.as_ptr(), INVALID_UTF8.len()) }.is_null());
        with_link_rules("$removeparam=clid", |rules| {
            assert_eq!(
                removed(rules, b"https://a.example/?clid=1&q=\xff", false),
                None
            );
            assert_eq!(
                removed(rules, b"https://a.example/?clid=1&q=2", false).as_deref(),
                Some("clid")
            );
        });
    }

    #[test]
    fn an_empty_list_has_no_rules() {
        assert_eq!(converted(b""), []);
        assert!(unsafe { xenon_link_rules(b"".as_ptr(), 0) }.is_null());
    }

    #[test]
    fn malformed_lines_are_counted_and_leave_the_others_working() {
        let list = "||ads.example^$nosuchoption\n##\n||\0^\n@@\n$$$\n||kept.example^";
        // The null byte reaches WebKit escaped, so it cannot cut off the filters after it.
        let blocks = [
            "^[a-z-]+://([^/]+\\.)?\0[^a-zA-Z0-9_.%-]",
            "^[a-z-]+://([^/]+\\.)?kept\\.example[^a-zA-Z0-9_.%-]",
        ];
        let blocks = blocks.map(|pattern| ("block".to_owned(), pattern.to_owned()));
        assert_eq!(rules(list), (blocks.to_vec(), 3));

        let list = "$removeparam=clid,nosuchoption\n@@removeparam\n$removeparam=ref";
        with_link_rules(list, |rules| {
            assert_eq!(
                removed(rules, b"https://a.example/?clid=1&ref=2", false).as_deref(),
                Some("ref")
            );
            assert_eq!(removed(rules, b"not an address", false), None);
        });
    }

    #[test]
    fn badfilter_cancels_only_the_filter_it_names() {
        // Whether the cancelled line comes before or after, the rest converts as if both were gone.
        // The same address with other options is another filter.
        let kept = "||kept.example^\n||ads.example^$script\n@@||ads.example/ok^$script\n##.ad";
        let (expected, skipped) = rules(kept);
        assert_eq!((expected.len(), skipped), (4, 0));
        for (cancelled, count) in [
            ("||ads.example^\nKEPT\n||ads.example^$badfilter", 2),
            ("||ads.example^$badfilter\nKEPT\n||ads.example^", 2),
            (
                "@@||ads.example/ok^\nKEPT\n@@||ads.example/ok^$badfilter",
                0,
            ),
            ("KEPT\n||absent.example^$badfilter", 1),
        ] {
            let list = cancelled.replace("KEPT", kept);
            assert_eq!(rules(&list), (expected.clone(), count), "{cancelled}");
        }
    }

    #[test]
    fn a_long_list_asks_for_little_memory_per_filter() {
        // One badfilter must not make every other filter cost a parser set of its own.
        const FILTERS: usize = 1_000;
        let mut list = "||ads0.example^$script\n||ads0.example^$script,badfilter\n".to_owned();
        for n in 1..=FILTERS {
            list += &format!("||ads{n}.example^$script\n");
        }
        // The first pass also fills the libraries' own caches.
        converted(list.as_bytes());
        let before = REQUESTS.get();
        let groups = converted(list.as_bytes());
        let requests = (REQUESTS.get() - before) / FILTERS;
        assert_eq!(groups[0].2, 2);
        // Parsing and writing a rule takes 12. With a FilterSet for each line it took 22 or more.
        assert!(requests <= 15, "{requests} requests for each filter");
    }

    #[test]
    fn only_parameter_rules_can_create_a_link_list() {
        let list = "||example.com/removeparam.js\n||ads.example^$domain=removeparam.test";
        assert!(link_rules(list).is_none());
    }

    #[test]
    fn malformed_exceptions_cannot_exempt_a_page() {
        let list = "$removeparam=ref\n@@||a.example/removeparam.js$document\n@@||a.example^$removeparam,removeparam";
        with_link_rules(list, |rules| {
            assert_eq!(
                removed(rules, b"https://a.example/removeparam.js?ref=1", true),
                None
            );
        });
    }

    #[test]
    fn a_blocking_match_is_not_a_page_exemption() {
        let rules = XenonLinkRules {
            rules: engine("||a.example^$document".to_owned()),
            exceptions: engine(String::new()),
        };
        assert_eq!(removed(&rules, b"https://a.example/?ref=1", false), None);
    }

    #[test]
    fn a_partial_removal_reports_the_repeated_name_once() {
        assert_eq!(
            removed_parameters(
                "https://a.example/?ref=keep&q=1&ref=drop&ref=drop#ref=2",
                "https://a.example/?ref=keep&q=1#ref=2"
            ),
            "ref"
        );
    }

    #[test]
    fn removed_parameters_come_one_to_a_line_and_an_exempt_page_as_a_star() {
        let list = "$removeparam=clid\n$removeparam=ref\n@@||kept.example^$removeparam=ref\n@@||archive.example^$removeparam";
        with_link_rules(list, |rules| {
            let both = removed(rules, b"https://a.example/?clid=1&q=2&ref=3", false).unwrap();
            assert_eq!(
                both.lines().collect::<HashSet<_>>(),
                HashSet::from(["clid", "ref"])
            );
            let exempt = |url: &str| removed(rules, url.as_bytes(), true);
            assert_eq!(
                exempt("https://kept.example/?clid=1&ref=3").as_deref(),
                Some("ref")
            );
            assert_eq!(
                exempt("https://archive.example/?clid=1").as_deref(),
                Some("*")
            );
            assert_eq!(exempt("https://a.example/?clid=1"), None);
        });
    }

    #[test]
    fn freeing_a_result_returns_all_its_memory() {
        let list = "||ads.example^\n@@||ads.example/ok^\n##.ad\n$removeparam=clid";
        let pass = || {
            assert_eq!(rules(list).0.len(), 3);
            with_link_rules(list, |rules| {
                assert!(removed(rules, b"https://a.example/?clid=1", false).is_some());
            });
            HELD.get()
        };
        // The first pass also fills the libraries' own caches, which stay.
        let held = pass();
        assert_eq!(pass(), held);
    }
}
