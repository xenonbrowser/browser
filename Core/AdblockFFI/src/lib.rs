use adblock::content_blocking::{
    CbLoadType, CbResourceType, CbRule, CbRuleEquivalent, CbTrigger, CbType,
};
use adblock::lists::{ParsedLine, parse_filter};
use adblock::request::Request;
use adblock::{Engine, FilterSet};
use serde::Serialize;
use std::collections::{BTreeMap, HashMap, HashSet};
use std::ffi::{CString, c_char, c_void};
use std::panic::{self, AssertUnwindSafe};
use std::{mem, ptr, slice, str};

/// Borrowed UTF-8.
#[repr(C)]
pub struct XenonText {
    bytes: *const u8,
    length: usize,
}

impl XenonText {
    /// # Safety
    /// Bytes that are not null must stay readable for `length` bytes while the result is in use.
    unsafe fn read(&self) -> Option<&str> {
        if self.bytes.is_null() {
            return Some("");
        }
        str::from_utf8(unsafe { slice::from_raw_parts(self.bytes, self.length) }).ok()
    }
}

#[repr(C)]
pub struct XenonRuleLists {
    owners: *const usize,
    owner_count: usize,
    lists: *const XenonText,
    list_count: usize,
    skipped: usize,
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

/// JSON arrays of at most `room` rules each, which all end with the rules in `ending`.
#[derive(Default)]
struct Lists {
    room: usize,
    ending: Vec<u8>,
    rules: usize,
    lists: Vec<Vec<u8>>,
}

impl Lists {
    fn add(&mut self, rule: &Rule) {
        // Rules of the maintained lists take about 200 bytes each, so a full list hardly ever moves.
        // Groups reuse a buffer of the same size, which keeps the peak lower than a closer fit.
        const RULE_BYTES: usize = 256;
        self.rules += 1;
        if self.room == 0 {
            return;
        }
        if (self.rules - 1).is_multiple_of(self.room) {
            self.close();
            let capacity = self.room.min(50_000) * RULE_BYTES + self.ending.len();
            self.lists.push(Vec::with_capacity(capacity));
        }
        let list = self.lists.last_mut().expect("a list was just opened");
        list.push(if list.is_empty() { b'[' } else { b',' });
        write_rule(list, rule);
    }

    fn close(&mut self) {
        if let Some(list) = self.lists.last_mut() {
            list.extend_from_slice(&self.ending);
            list.push(b']');
        }
    }
}

/// The rules of filters that the same sources declare.
#[derive(Default)]
struct Group {
    blocks: Lists,
    hides: Lists,
    /// Each after a comma, ready to end a list of blocks.
    exceptions: Vec<u8>,
    exception_count: usize,
    cancelled: HashSet<u64>,
}

impl Group {
    /// Whether WebKit has rules for the filter on `line`, which has no space around it.
    fn add(&mut self, line: &str) -> bool {
        // Do not turn unhide rules into extra hides or procedural syntax into CSS.
        if line.len() < 3 || !line.is_ascii() || line.contains("#@#") || line.contains("#?#") {
            return false;
        }
        let Ok(filter) = parse_filter(line, true, Default::default()) else {
            return false;
        };
        if let ParsedLine::Network(filter) = &filter
            && (filter.is_badfilter()
                || !self.cancelled.is_empty() && self.cancelled.contains(&filter.get_id()))
        {
            return false;
        }
        let Ok(rules) = CbRuleEquivalent::try_from(filter) else {
            return false;
        };
        let mut rules: Vec<CbRule> = rules.into_iter().collect();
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
            return false;
        }

        let excluded = excluded_resources(line);
        if !excluded.is_empty() {
            // A negative-only list covers subresources. Discard the additional
            // document trigger Brave uses to approximate frame handling.
            rules.truncate(1);
        }
        for mut rule in rules {
            // A party-specific mixed rule needs separate frame scoping.
            if let Some(types) = &mut rule.trigger.resource_type
                && types.len() > 1
                && types.remove(&CbResourceType::Document)
                && excluded.is_empty()
            {
                let mut frame = rule.clone();
                frame.trigger.resource_type = Some([CbResourceType::Document].into());
                self.write(webkit_rule(frame, line, &[]));
            }
            self.write(webkit_rule(rule, line, &excluded));
        }
        true
    }

    fn write(&mut self, rule: Rule) {
        match rule.action.typ {
            CbType::IgnorePreviousRules => {
                self.exceptions.push(b',');
                write_rule(&mut self.exceptions, &rule);
                self.exception_count += 1;
            }
            CbType::CssDisplayNone => self.hides.add(&rule),
            _ => self.blocks.add(&rule),
        }
    }
}

/// The lists of blocks, then of hides, and the number of filters and rules left out.
fn convert(filters: &[&str], exceptions: &[&str], limit: usize) -> (Vec<Vec<u8>>, usize) {
    let mut skipped = filters.len() + exceptions.len();
    if limit == 0 {
        return (Vec::new(), skipped);
    }
    let mut group = Group::default();
    group.hides.room = limit;
    // badfilter cancels another line, before or after its own.
    group.cancelled = filters
        .iter()
        .chain(exceptions)
        .filter(|line| line.contains("badfilter"))
        .filter_map(|line| match parse_filter(line, true, Default::default()) {
            Ok(ParsedLine::Network(filter)) if filter.is_badfilter() => Some(filter.get_id()),
            _ => None,
        })
        .collect();
    skipped -= exceptions.iter().filter(|line| group.add(line)).count();
    // Only a filter that starts with @@ makes an exception, so every list can end with all of them.
    group.blocks.room = limit.saturating_sub(group.exception_count);
    group.blocks.ending = mem::take(&mut group.exceptions);
    skipped -= filters.iter().filter(|line| group.add(line)).count();
    if group.blocks.room == 0 {
        // Never apply a block without all its exceptions or exceed WebKit's limit.
        skipped += group.blocks.rules + group.exception_count;
    }
    group.blocks.close();
    group.hides.close();
    let mut lists = group.blocks.lists;
    lists.append(&mut group.hides.lists);
    (lists, skipped)
}

/// Filters by the sources that declare them, each filter once and in the order of its first source.
#[derive(Default)]
struct Shared<'a> {
    groups: BTreeMap<Vec<usize>, Vec<&'a str>>,
    /// The sources of each filter.
    owners: HashMap<&'a str, Vec<usize>>,
    /// The filters of each source that start with @@.
    exceptions: Vec<Vec<&'a str>>,
}

impl<'a> Shared<'a> {
    fn new(sources: &[&'a str]) -> Self {
        // The characters that end a line in Swift.
        const LINE_ENDS: [char; 7] = [
            '\n', '\r', '\u{b}', '\u{c}', '\u{85}', '\u{2028}', '\u{2029}',
        ];
        let mut shared = Self::default();
        let mut filters = Vec::new();
        for (index, source) in sources.iter().enumerate() {
            let mut exceptions = Vec::new();
            for filter in source.split(LINE_ENDS).map(str::trim) {
                if filter.is_empty() || filter.starts_with(['!', '[']) {
                    continue;
                }
                let owners = shared.owners.entry(filter).or_default();
                if owners.last() == Some(&index) {
                    continue;
                }
                if filter.starts_with("@@") {
                    exceptions.push(filter);
                } else if owners.is_empty() {
                    filters.push(filter);
                }
                owners.push(index);
            }
            shared.exceptions.push(exceptions);
        }
        for filter in filters {
            let owners = &shared.owners[filter];
            match shared.groups.get_mut(owners) {
                Some(group) => group.push(filter),
                None => drop(shared.groups.insert(owners.clone(), vec![filter])),
            }
        }
        shared
    }

    /// Every group needs its own exceptions. A shared block is exempt only when all owners allow it.
    fn exceptions(&self, group: &[usize]) -> Vec<&'a str> {
        let allowed = |filter: &&str| {
            let owners = &self.owners[filter];
            group.iter().all(|index| owners.contains(index))
        };
        let first = self.exceptions[group[0]].iter().copied();
        first.filter(allowed).collect()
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
    let sources = unsafe { slice::from_raw_parts(sources, count) };
    let sources: Option<Vec<_>> = sources.iter().map(|text| unsafe { text.read() }).collect();
    let Some(sources) = sources else { return };
    let shared = Shared::new(&sources);
    for (owners, filters) in &shared.groups {
        let exceptions = shared.exceptions(owners);
        // A malformed downloaded list must never unwind through Swift.
        let (lists, skipped) = panic::catch_unwind(|| convert(filters, &exceptions, limit))
            .unwrap_or_else(|_| (Vec::new(), filters.len() + exceptions.len()));
        let lists: Vec<_> = lists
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
                skipped,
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
        if line.starts_with('!') || !line.contains("removeparam") {
            continue;
        }
        let Some(exception) = line.strip_prefix("@@") else {
            if parse_filter(line, false, Default::default()).is_ok() {
                rules.push_str(line);
                rules.push('\n');
            }
            continue;
        };
        // An exception exempts what the same rule without its @@ would remove. One that names no
        // parameter exempts the page, so match it as a rule for the page itself.
        let Some((pattern, options)) = exception.rsplit_once('$') else {
            continue;
        };
        let options = options.split(',').map(|option| match option {
            "removeparam" => "document",
            _ => option,
        });
        exceptions.push_str(pattern);
        exceptions.push('$');
        exceptions.push_str(&options.collect::<Vec<_>>().join(","));
        exceptions.push('\n');
    }
    (!rules.is_empty()).then(|| XenonLinkRules {
        rules: engine(rules),
        exceptions: engine(exceptions),
    })
}

/// Names of the parameters `engine` removes from a page's address, or `*` when it matches the page.
fn parameters(engine: &Engine, url: &str) -> Option<String> {
    fn names(url: &str) -> HashSet<&str> {
        let url = url.split('#').next().unwrap_or_default();
        let query = url.split_once('?').map_or("", |parts| parts.1);
        // adblock-rust leaves a parameter without a value alone.
        query
            .split('&')
            .filter_map(|field| field.split_once('='))
            .filter(|(_, value)| !value.is_empty())
            .map(|(name, _)| name)
            .collect()
    }
    let result = engine.check_network_request(&Request::new(url, url, "document", "GET").ok()?);
    if result.filter.is_some() {
        return Some("*".to_owned());
    }
    let rewritten = result.rewritten_url?;
    let removed: Vec<_> = names(url).difference(&names(&rewritten)).copied().collect();
    Some(removed.join("\n"))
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
        let bytes = unsafe { slice::from_raw_parts(text, length) };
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
        let url = str::from_utf8(unsafe { slice::from_raw_parts(url, length) }).ok()?;
        let engine = if exempt {
            &rules.exceptions
        } else {
            &rules.rules
        };
        CString::new(parameters(engine, url)?).ok()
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
        let source = XenonText {
            bytes: list.as_ptr(),
            length: list.len(),
        };
        let mut groups = Vec::<Converted>::new();
        unsafe { xenon_convert_filters(&source, 1, 50_000, (&raw mut groups).cast(), receive) };
        groups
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
        assert_eq!(rules(list), (blocks.to_vec(), 4));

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
                2,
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
