#if !SWIFT_PACKAGE && os(iOS)
import Foundation
import JavaScriptCore
import XCTest
@testable import Xenon
import XenonCore

final class SessionCookieRulesTests: BrowserSessionTestCase {
    /// Runs the shipped script with each bundled rule on a page built from that rule, with every optional category on
    /// or off, known or unknown to the rule, with its refusal or the elements it looks for first missing, and with one
    /// more category that the rule has no name for.
    func testNoBundledRuleAcceptsOptionalCookies() async throws {
        let source = await PageTools.consentSource.value?.engine
        let script = try XCTUnwrap(source)
        let list = try XCTUnwrap(Bundle.main.resourceURL).appending(path: "ConsentOMatic/Rules.json")
        let rules = try String(contentsOf: list, encoding: .utf8)
        let bundled = try XCTUnwrap(script.range(of: rules), "The script does not hold the bundled rules")
        let context = try XCTUnwrap(JSContext())
        var errors: [String] = []
        context.exceptionHandler = { errors.append($1?.toString() ?? "") }
        context.evaluateScript(Self.modelledPages)
        context.evaluateScript("""
            let serializedRules = 0, serializedSaves = 0;
            const engine = function(only, window, document, location, setTimeout, setInterval, clearTimeout, clearInterval,
                                    MutationObserver, HTMLElement, console) {
            // Count work in the shipped script only, leaving the fixture's rule copies out.
            const JSON = Object.create(globalThis.JSON);
            JSON.stringify = (value, ...args) => {
              if (value?.methods) serializedRules++;
              if (value?.name === 'SAVE_CONSENT') serializedSaves++;
              return globalThis.JSON.stringify(value, ...args);
            };
            \(script.replacingCharacters(in: bundled, with: "[only]"))
            };
            const {$schema, ...bundled} = Object.assign({}, ...\(rules));
            for (const [name, rule] of Object.entries(bundled)) for (let missing = 0; missing < 32; missing++) {
              const scene = {on: !(missing & 1), unknown: !!(missing & 2), stubborn: !!(missing & 4), bare: !!(missing & 8),
                             extra: !!(missing & 16)};
              start({[name]: JSON.parse(JSON.stringify(rule))}, scene, engine);
            }
            """)
        while context.evaluateScript("step()").toBool() {}
        let faults = context.evaluateScript("""
            [...new Set(runs.flatMap(({rule, faults}) => faults.map(fault => `${rule} ${fault}`)))]
            """).toArray() as? [String]
        XCTAssertEqual(faults, [])
        // A rule whose buttons the engine never looked for proves nothing, and neither does an engine that presses none.
        let rulesWhere = { (test: String) in
            Set(context.evaluateScript("runs.filter(run => \(test)).map(({rule}) => rule)").toArray() as? [String] ?? [])
        }
        let all = rulesWhere("true")
        XCTAssertEqual(all.subtracting(rulesWhere("run.reached")), [])
        XCTAssertGreaterThan(rulesWhere("run.answered").count, all.count / 2)
        XCTAssertEqual(context.evaluateScript("serializedRules").toInt32(), 0, "Click checks serialized entire CMP rules")
        XCTAssertEqual(context.evaluateScript("serializedSaves").toInt32(), 0, "Click checks serialized save methods")
        XCTAssertEqual(errors, [])
    }

    private static let modelledPages = #"""
        const list = value => [value ?? []].flat();
        const text = part => list(part?.textFilter).slice(0, 1).map(words => `“${words.toLowerCase()}”`).join('');
        const name = ({parent, target}) => [parent, target].filter(Boolean).map(
          part => part.selector + text(part) + text(part.childFilter?.target)).join(' ');
        const refuses = /object all|not accept|reject|refus|declin|den(y|ied)|disallow|disable|without|necessary|essential|mandatory|only|none|accept-no-/i;
        const accepts = /accept|agree|allow/i;

        /// The page a rule expects: its optional categories, its buttons and what they are for, and its site.
        function describe(rule) {
          const page = {categories: {}, buttons: [], opens: [], saves: [], declines: [], conditions: [], hidden: [],
                        styles: {}, words: {}, host: 'example.com'};
          const visit = (node, method, base) => {
            if (!node || typeof node !== 'object') return;
            const at = found => found.target?.selector === ':scope' ? base : found.target && name(found);
            const presses = action => {
              const found = [];
              JSON.stringify(action ?? null, (_, value) => { if (/click/.test(value?.type)) found.push(at(value)); return value; });
              return found.filter(Boolean);
            };
            if (node.type === 'url' && !node.negated) page.host = list(node.url)[0];
            if (node.type === 'ifcss') page.conditions.push(at(node));
            if (node.displayFilter === false) page.hidden.push(name({target: node}));
            for (const words of list(node.textFilter)) page.words[words.toLowerCase()] ??= list(node.textFilter)[0].toLowerCase();
            for (const {option, value, negated} of node.styleFilters ?? []) (page.styles[node.selector] ??= {})[option] = negated ? '' : value;
            if (/click/.test(node.type)) {
              const purpose = {OPEN_OPTIONS: page.opens, SAVE_CONSENT: page.saves}[method] ?? [];
              for (const names of [page.buttons, purpose]) names.push(...presses(node));
            }
            const declining = {ifallownone: node.trueAction, ifallowall: node.falseAction}[node.type];
            page.declines.push(...presses(declining).filter(label => !accepts.test(label) && !/save/i.test(label)));
            for (const {matcher, toggleAction, trueAction, falseAction} of node.consents ?? []) {
              const on = {css: matcher, onoff: matcher?.onMatcher}[matcher?.type], off = matcher?.offMatcher;
              const names = {
                on: on?.target ? [at(on)] : [], off: off ? [at(off)] : [], box: matcher?.type === 'checkbox' ? [at(matcher)] : [],
                toggles: presses(toggleAction), enables: presses(trueAction), disables: presses(falseAction)
              };
              const optOut = !!matcher?.negated;
              const [key] = [names.box, names.toggles, names.on, names.disables].flat();
              const category = page.categories[key] ??= {...names, optOut};
              category.both ||= category.optOut !== optOut; // One selector for a "do not sell" switch and for its opposite.
            }
            const root = /foreach|runrooted/.test(node.type) ? name(node) : base;
            Object.values(node).forEach(value => visit(value, method, root));
          };
          visit(rule.detectors);
          for (const method of rule.methods) visit(method.action, method.name);
          page.categories = Object.values(page.categories);
          return page;
        }

        const runs = [];
        /// Runs the shipped script on a page that has everything the rule names, except what `scene` leaves out.
        function start(rules, scene, script) {
          const [rule] = Object.values(rules), page = describe(rule), opened = new Set();
          const run = {rule: Object.keys(rules)[0], scene, faults: [], timers: new Map(), now: 0, reached: !page.buttons.length};
          for (const category of page.categories) category.enabled = scene.on;
          let refused = false, declined = false;
          const isOne = (names, label) => names.some(known => label.endsWith(known));
          // The longest name is the most specific one. Several controls may end in `input`.
          const control = (label, kinds) => page.categories.flatMap(category => kinds.flatMap(
            kind => category[kind].filter(known => label.endsWith(known)).map(({length}) => ({category, kind, length}))))
            .reduce((best, other) => other.length > best.length ? other : best, {length: 0});
          const exists = label => {
            if (label.includes('dg-consent-banner')) return false; // Xenon's own rule, on no other banner's page.
            const {category, kind} = control(label, ['on', 'off', 'box', 'toggles', 'enables', 'disables']);
            const isButton = isOne(page.buttons, label);
            run.reached ||= isButton || page.buttons.some(known => label.endsWith(known.split('“')[0]));
            if (category) {
              if (scene.unknown) return false;
              if (kind !== 'toggles' || !category.box.length) category.seen = true;
              if (kind === 'on' && !category.off.includes(category.on[0])) return category.enabled;
              return kind !== 'off' || category.on.includes(category.off[0]) || !category.enabled;
            }
            if (scene.stubborn && refuses.test(label) && !accepts.test(label)) return false;
            return !scene.bare || isButton || !isOne(page.conditions, label);
          };
          const press = label => {
            const {category, kind} = control(label, ['toggles', 'enables', 'disables']);
            if (category) {
              const wasOff = !category.enabled;
              category.enabled = kind === 'toggles' ? wasOff : kind === 'enables';
              if (kind === 'disables') refused = true;
              if (wasOff && category.enabled && !category.both) run.faults.push(`switched on ${label}`);
              return;
            }
            // One button may open the choices and, once they are open, save them.
            const opens = isOne(page.opens, label) && !opened.has(label);
            opened.add(label);
            const saves = !opens && isOne(page.saves, label);
            const seen = page.categories.filter(category => category.seen);
            if (seen.length ? seen.every(category => !category.enabled) : false) refused = true;
            const saysNo = refuses.test(label) || isOne(page.declines, label);
            if (saysNo) refused = declined = true;
            else if (saves && scene.extra && !declined) run.faults.push(`saved an unknown category with ${label}`);
            else if (!refused && (saves ? scene.on || !page.categories.length : accepts.test(label))) run.faults.push(`accepted with ${label}`);
            run.answered ||= refused && !opens;
          };
          class Element {
            constructor(path, parent) { Object.assign(this, {path, parent, text: '', child: ''}); }
            get label() { return this.path + this.text + this.child; }
            // Has whichever words the rule looks for first.
            get textContent() {
              const words = {toLowerCase: () => words, replace: () => words, trim: () => words, indexOf: wanted => {
                this.text = `“${scene.unknown ? page.words[wanted] : wanted}”`;
                if (!exists(this.label)) return -1;
                if (this.parent) this.parent.child = this.text;
                return 0;
              }};
              return words;
            }
            get offsetHeight() { return isOne(page.hidden, this.label) ? 0 : 1; }
            get type() { return control(this.label, ['box']).category ? 'checkbox' : ''; }
            get checked() {
              const {category} = control(this.label, ['box']);
              return !!category && category.enabled !== category.optOut;
            }
            querySelectorAll(selector) { return query(`${this.label} ${selector}`, this); }
            get isConnected() { return true; }
            get parentElement() { return this.parent ?? null; }
            getRootNode() { return document; }
            contains() { return false; }
            getBoundingClientRect() { return {left: 0, top: 0, width: 1, height: 1}; }
            matches() { return false; }
            closest() { return null; }
            click() { press(this.label); }
            dispatchEvent({type}) { if (type === 'mouseup') press(this.label); }
          }
          // Asked for whatever is on, the page also shows the categories the rule has no name for.
          const query = (path, parent) => {
            if (path.includes(':checked')) return scene.extra || page.categories.some(({enabled, seen}) => enabled && !seen) ? [new Element('unknown')] : [];
            return exists(path) ? [new Element(path, parent)] : [];
          };
          const location = {host: page.host, origin: 'null'};
          const window = {location, addEventListener() {}, focus() {}, close() {},
            getComputedStyle: ({path}) => page.styles[Object.keys(page.styles).find(selector => path.endsWith(selector))] ?? {}};
          window.parent = JSON.stringify(rule).includes('"iframeFilter":true') ? {location: {}} : window;
          const document = {contentType: 'text/html', body: {focus() {}}, querySelectorAll: selector => query(selector),
            querySelector: selector => query(selector)[0],
            createEvent: () => ({initMouseEvent(type) { this.type = type; }})};
          let next = 0;
          const setTimeout = (body, delay = 0, repeat = 0) => {
            run.timers.set(++next, {body, at: run.now + Number(delay), repeat});
            return next;
          };
          const clear = id => run.timers.delete(id);
          class MutationObserver { observe() {} disconnect() {} }
          const console = new Proxy({}, {get: () => () => {}});
          script(rules, window, document, location, setTimeout, (body, delay) => setTimeout(body, delay, delay), clear, clear,
                 MutationObserver, Element, console);
          runs.push(run);
        }

        /// Fires every page's next timer, and says whether any had one. Promises settle between calls.
        function step() {
          const waiting = runs.filter(run => run.timers.size);
          for (const run of waiting) {
            const [id, timer] = [...run.timers].reduce((first, other) => other[1].at < first[1].at ? other : first);
            run.now = timer.at;
            if (timer.repeat) timer.at += timer.repeat; else run.timers.delete(id);
            timer.body();
          }
          return waiting.length > 0;
        }
        """#
}
#endif
