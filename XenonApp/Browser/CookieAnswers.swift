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
          const rules = \(rules);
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
          // The pinned TrustArc bar rule only opens the settings, expecting them in a frame of their own.
          // The current panel is a shadow root in the page. Save there only once every choice reads No.
          const trustArc = rules.trustarcbar?.methods;
          const settings = trustArc?.find(method => method.name === 'OPEN_OPTIONS')?.action;
          if (settings?.type === 'list') {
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
                falseAction: {type: 'click', ...inPanel('.trustarc-primary-btn.submit'), noTimeout: true}}}});
          }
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
