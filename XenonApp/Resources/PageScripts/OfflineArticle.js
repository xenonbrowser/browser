html => {
  const template = document.createElement("template");
  template.innerHTML = html;
  const root = template.content;
  root.querySelectorAll("script,style,nav,footer,form,noscript,iframe,template").forEach(el => el.remove());
  const article = root.querySelector("article") || root.querySelector("main") || root;
  const blocks = [...article.querySelectorAll("h1,h2,h3,h4,p,pre,li,blockquote")];
  return blocks.length ? blocks.filter(b => !b.querySelector("p,li"))
      .map(b => b.textContent.trim()).filter(Boolean).join("\n\n") : article.textContent.trim();
}
