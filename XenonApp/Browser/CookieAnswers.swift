import Foundation
import XenonCore

extension PageTools {
    // WKUserScript runs a classic script. The pinned modules import each other's named classes,
    // so link them in one private scope once, off the UI actor. Each frame owns its own engine.
    // ponytail: rules refresh with app releases. Update them separately if CMPs drift between releases.
    static let consentSource = Task.detached { () -> String? in
        guard let directory = Bundle.main.resourceURL?.appending(path: "ConsentOMatic"),
              let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil),
              let rules = try? String(contentsOf: directory.appending(path: "Rules.json"), encoding: .utf8) else { return nil }
        var modules = ""
        for file in files.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) where file.pathExtension == "js" {
            guard let source = try? String(contentsOf: file, encoding: .utf8) else { return nil }
            modules += source.replacingOccurrences(of: #"(?m)^import .*?$|^export (default )?"#,
                                                   with: "", options: .regularExpression) + "\n"
        }
        return """
        (() => {
          'use strict';
          if (document.contentType !== 'text/html' || !document.body) return;
          \(modules)
          // One entry per file, in the order of the extension's own list. A later file replaces an earlier rule.
          const rules = Object.assign({}, ...\(rules));
          delete rules.$schema;
          const ancestors = location.ancestorOrigins;
          const origin = ancestors?.length ? ancestors.item(ancestors.length - 1) : location.origin;
          const chrome = {
            runtime: {sendMessage: (_, reply) => reply(origin + '/')},
            storage: {sync: {get: (defaults, reply) => reply(defaults)}}
          };
          ConsentEngine.topFrameUrl = origin === "null" ? location.host : new URL(origin).host;
          ConsentEngine.generalSettings = {hideInsteadOfPIP: true};
          ConsentEngine.debugValues = {skipHideMethod: true};
          const declined = Object.fromEntries(Object.keys(GDPRConfig.defaultValues).map(key => [key, false]));
          // The engine marks a match as tried before checking visibility. Leave hidden
          // banners to its normal five-second scan without restarting the deadline.
          class VisibleConsentEngine extends ConsentEngine {
            findCMP() {
              return super.findCMP().filter(cmp => {
                try { return cmp.isShowing(); }
                catch { return false; } // An incomplete banner must not block other matches.
              });
            }
          }
          // The engine presses whatever a rule names, and some rules only accept. Never press a button that accepts
          // everything. Press one that accepts or saves only after a refusal, unless it is a refusal itself.
          const refuses = /reject|refus|declin|den(y|ied)|disallow|disable|without|do not accept|accept-no-|(?<!un)necessary|(?<!non-)essential|mandatory|['"-]none/i;
          // "Accept selected" is a way of saving, so it is judged like one.
          const accepts = /(accept|agree|allow)(?!.{0,3}(selected|partial|some|valgte))|optin\\b|yes\\b|"consent"/i;
          // The last one is a switch chosen for being off.
          const optsIn = /(accept|allow|agree)all(?!.?select)|(?<![a-z]|view.)all(?![a-z])|aria-checked\\W*false/i;
          const optIns = new Set(), opened = new Set(), known = new Set(), checkboxes = [], target = action => JSON.stringify(action.config.target);
          let step, choosing = null, refused = false;
          const around = (type, name, body) => {
            const original = type.prototype[name];
            type.prototype[name] = function(...given) { return body.call(this, () => original.apply(this, given), ...given); };
          };
          const choose = async (choice, run) => {
            const clicks = ConsentEngine.singleton.numClicks, outer = choosing;
            choosing = choice;
            try { await run(); } finally { choosing = outer; }
            return ConsentEngine.singleton.numClicks > clicks;
          };
          around(CMP, 'runMethod', function(run, name) {
            if (!this.isCustomMethod(name)) step = name;
            return run();
          });
          for (const type of [IfAllowAllAction, IfAllowNoneAction]) {
            around(type, 'execute', async function(run) {
              if (await choose(this, run) && /^(DO|SAVE)_/.test(step)) refused = true;
            });
          }
          around(Consent, 'setEnabled', async function(run) {
            const checkbox = this.enabledMatcher instanceof CheckboxMatcher;
            if (checkbox) checkboxes.push([this, Tools.base]);
            if (this.trueAction?.config.target) optIns.add(target(this.trueAction));
            const {matcher, toggleAction, falseAction} = this.config;
            for (const part of [matcher, matcher?.onMatcher, matcher?.offMatcher, toggleAction, falseAction]) {
              const control = part?.target && Tools.find(part).target;
              if (control) known.add(control);
            }
            const clicked = await choose(this, run);
            let off = false;
            try { off = !this.isEnabled(); } catch {} // The category is not on this page, or never shows its state.
            // A checkbox reports its new state at once. Other controls may still be redrawing.
            if (checkbox ? off : clicked || off
                && this.toggleAction?.config.target && Tools.find(this.toggleAction.config).target) refused = true;
          });
          const leftOn = ([category, base]) => {
            const current = Tools.base;
            Tools.setBase(base);
            try { return category.isEnabled() && !Tools.find(category.enabledMatcher.config).target.disabled; }
            catch { return false; } // It left the page.
            finally { Tools.setBase(current); }
          };
          // A category the rule has no name for would be saved as it stands. Look for one in the part of the page that
          // holds the save button and the known categories.
          const needed = '(?:necessary|required|essential|notwendig|erforderlich|essen[zt]i|n[øöo]dv[eä]nd|necess?[aá]ri|nécessaire|noodzakelijk|välttämät|niezbędn)';
          const required = new RegExp(needed, 'i');
          // “Non-essential”, “not strictly necessary” and “nicht unbedingt erforderlich” name an optional category.
          const optional = new RegExp('(?:un?|non?|not|in|o)' + needed + '|(?<![a-zà-ž])(?:non?|not|nicht|keine|pas|ikke|inte|icke|niet|ei|nie|não|nao)'
            + '(?:[^a-zà-ž]+[a-zà-ž]+){0,2}[^a-zà-ž]+' + needed, 'i');
          const isRequired = name => required.test(name) && !optional.test(name);
          const unknownOn = control => {
            const categories = [...known].filter(category => category.isConnected);
            let panel = control.parentElement;
            while (panel && !categories.every(category => panel.contains(category))) panel = panel.parentElement;
            const isKnown = input => categories.some(category => category.contains(input) || input.contains(category) || category.control === input);
            return [...(categories.length && panel || control.getRootNode()).querySelectorAll(
              'input[type=checkbox]:checked:enabled, [role=switch][aria-checked=true]:not([aria-disabled=true], :disabled)')]
              .some(input => !isKnown(input) && !input.closest('[class*=always-active i]') && !isRequired([input.id, input.name, input.ariaLabel,
                ...[...input.labels ?? []].map(label => label.textContent)].join(' ')));
          };
          const mayPress = action => {
            const name = target(action), control = Tools.find(action.config).target;
            const {verified} = action.config;
            if (verified) return verified === true || verified();
            // Opening the choices is a rule of its own on some banners. Pressing again could close them.
            if (step === 'UTILITY') opened.add(control);
            else if (step === 'OPEN_OPTIONS' && opened.has(control)) return false;
            if (choosing instanceof Consent) {
              // A rule can read one checkbox and press another, which may be off already.
              const {enabledMatcher: matcher} = choosing;
              return !(matcher instanceof CheckboxMatcher && !matcher.config.negated
                       && control?.type === 'checkbox' && !control.checked);
            }
            if (refuses.test(name)) return true;
            if (optsIn.test(name) || optIns.has(name)) return false;
            // Some rules save as the last step of answering, with the button their save method names.
            const saves = step === 'SAVE_CONSENT' || step === 'DO_CONSENT' && JSON.stringify(
              rules[action.cmp.name].methods.find(method => method.name === 'SAVE_CONSENT') ?? null).includes(name);
            if (saves && (checkboxes.some(leftOn) || known.size && control && unknownOn(control))) return false;
            if (refused) return true;
            if (accepts.test(name)) return false;
            if (choosing ? !/save/i.test(name) : !saves && !/accept|agree|allow/i.test(name)) return true;
            // Saving is a refusal too when everything is off, even if the rule has no name for any of it.
            return !known.size && JSON.stringify(rules[action.cmp.name]).includes('"consents":') && !!control && !unknownOn(control);
          };
          for (const type of [ClickAction, MultiClickAction]) {
            around(type, 'execute', async function(run) { if (mayPress(this)) await run(); });
          }
          // The pinned OneTrust rule misspells childFilterNegated, so it never matches. Keep it for the open panels that
          // the rules for OneTrust's current layouts do not know.
          const oneTrust = rules.onetrust?.detectors[0].presentMatcher[0].target;
          if (oneTrust) {
            oneTrust.selector = ':root:has(.category-item):not(:has(.otPcPanel, .otPcCenter, .otPcPopup, .otPcTab)) #onetrust-banner-sdk';
            delete oneTrust.childFilter;
          }
          // The pinned TrustArc bar rule only opens the settings, expecting them in a frame of their own.
          // The current panel is a shadow root in the page. Save there only once every choice reads No.
          const trustArc = rules.trustarcbar?.methods;
          const opener = trustArc?.find(method => method.action);
          const settings = opener?.action;
          if (settings?.type === 'list') {
            opener.name = 'OPEN_OPTIONS'; // As a utility it would hand over to a rule that only waits for the panel to close.
            const inPanel = selector => ({parent: {selector: '.trustarc_newcm_container'}, target: {selector}});
            const choice = '.stv-radio-buttons-wrapper', no = '.trustarc-optout-btn';
            const unrefused = inPanel(`${choice}:not(:has(${no}[aria-selected=true])), .trustarc-optin-btn[aria-selected=true]`);
            const wait = {type: 'waitcss', retries: 100, waitTime: 50};
            // An older panel is an iframe that answers itself. Waiting on it here would end by taking
            // focus from a field the person has since started typing in.
            settings.actions.push({...wait, target: {selector: '.truste_popframe'}},
              {type: 'ifcss', target: {selector: 'iframe.truste_popframe'}, falseAction: {...wait, ...inPanel(choice)}});
            trustArc.push(
              {name: 'DO_CONSENT', action: {type: 'list', actions: [
                {type: 'multiclick', ...inPanel(no)},
                {...wait, ...unrefused, negated: true, retries: 20}]}},
              {name: 'SAVE_CONSENT', action: {type: 'ifcss', ...inPanel(choice), trueAction: {type: 'ifcss', ...unrefused,
                falseAction: {type: 'click', ...inPanel('.trustarc-primary-btn.submit'), noTimeout: true, verified: true}}}});
          }
          // No pinned rule knows DataGrail. Its banner is a shadow root with a refusal, or a notice that an opt-out
          // signal such as Global Privacy Control was honored. Closing either one before a choice is stored would
          // store every category as on, so close only the notice, and only once the choice is there.
          const inDataGrail = (selector, displayFilter) => ({parent: {selector: '.dg-consent-banner'}, target: {selector, displayFilter}});
          const choiceStored = () => /(^|; )datagrail_consent_preferences(_s)?=[^:|;]+:[01](\\|[^:|;]+:[01])*(;|$)/.test(
            document.cookie.replace(/%3A/gi, ':').replace(/%7C/gi, '|'));
          rules.datagrail = {
            detectors: [{presentMatcher: {type: 'css', ...inDataGrail('.dg-app', true)}}],
            methods: [{name: 'DO_CONSENT', action: {type: 'ifcss', ...inDataGrail('.dg-button.reject_all'),
              trueAction: {type: 'click', ...inDataGrail('.dg-button.reject_all')},
              falseAction: {type: 'ifcss', ...inDataGrail('.dg-browser-signal-notice'),
                trueAction: {type: 'click', ...inDataGrail('.dg-header-close'), verified: choiceStored}}}}]
          };
          ConsentEngine.singleton = new VisibleConsentEngine(rules, declined, () => {});
          // The pinned ChefCookie rule has only an opt-in action. Its Accept button also
          // saves settings, so never let the generic click run without a verified refusal.
          const chef = ConsentEngine.singleton.cmps.find(cmp => cmp.name === 'chefcookie');
          if (chef) {
            const unique = (root, selector) => {
              const matches = root?.querySelectorAll(selector);
              return matches?.length === 1 ? matches[0] : null;
            };
            const profiling = banner => {
              const titles = [...banner.querySelectorAll('.chefcookie__group-title')].filter(
                title => title.textContent.trim() === 'Cookie di profilazione - facoltativi');
              if (titles.length !== 1 || !titles[0].getClientRects().length) return null;
              const group = titles[0].closest('.chefcookie__group');
              if (!banner.contains(group) || unique(group, '.chefcookie__group-title') !== titles[0]) return null;
              const input = unique(group, 'input[type=checkbox]');
              if (input?.closest('.chefcookie__group') !== group) return null;
              return input?.matches(':enabled') && !input.indeterminate ? input : null;
            };
            let choice;
            chef.methods.get('DO_CONSENT').execute = async function() {
              const banner = unique(document, '.chefcookie');
              choice = banner && profiling(banner);
              if (choice?.checked) {
                choice.click();
                await this.waitTimeout(this.timeout);
              }
            };
            chef.methods.get('SAVE_CONSENT').execute = () => {
              const banner = unique(document, '.chefcookie');
              const save = unique(banner, '.chefcookie__button--accept');
              if (choice && save?.getClientRects().length && profiling(banner) === choice && !choice.checked) {
                save.click();
              }
            };
          }
        })();
        """
    }
}
