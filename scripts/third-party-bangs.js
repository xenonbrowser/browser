// Prints Kagi's bang list in the shape BangTable decodes. osascript runs it, since a build from the Xcode GUI has no Node:
// osascript -l JavaScript scripts/third-party-bangs.js <folder with bangs.json and kagi_bangs.json>
ObjC.import("Foundation");

function run([folder]) {
  const read = name => JSON.parse(
    ObjC.unwrap($.NSString.stringWithContentsOfFileEncodingError(`${folder}/${name}`, $.NSUTF8StringEncoding, null)));
  const keys = ({ t, ts = [] }) => [t, ...ts].map(key => key.toLowerCase());
  // An address without a host is a search on Kagi itself, and `x` splits the query with a pattern. Left out, both reach
  // the search engine as typed, like any bang Xenon does not know.
  const bangs = read("bangs.json").filter(({ u, x }) => /^https?:/.test(u) && !x);
  const kagi = new Set(read("kagi_bangs.json").flatMap(keys));
  const taken = bangs.flatMap(keys).filter(key => kagi.has(key));
  if (taken.length) throw new Error("Bangs of Kagi's own are in the list: !" + taken.join(", !"));

  return JSON.stringify(bangs.map(({ t, ts, s, d, ad, u, c, fmt }) => {
    // What a bang without a query opens.
    let home = "https://" + d;
    if (fmt?.includes("open_base_path")) home = /^https?:\/\/[^/?#]+/.exec(u)[0] + "/";
    if (fmt?.includes("open_snap_domain") && ad) home = "https://" + ad;
    return {
      k: t, a: ts, n: s, c,
      u: u.replaceAll("{{{s}}}", "{query}"),
      // Some sites give every user a host: https://{{{s}}}.example.com/
      h: home.replace("{{{s}}}.", ""),
      f: fmt?.filter(flag => flag.startsWith("url_encode_")),
    };
  }));
}
