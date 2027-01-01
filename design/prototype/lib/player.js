/* Runs the screen files in screens.js: {{value}} holes, <sc-if>, <sc-for>, <dc-import>, and one
   class per screen with state, setState and renderVals(). Nothing here is part of the design. */
class DCLogic extends React.Component { render() { return this.__tpl(this.renderVals()); } }
const EVENTS = { onclick: 'onClick', onchange: 'onChange', onkeydown: 'onKeyDown', onkeyup: 'onKeyUp', onpointerdown: 'onPointerDown', onpointerup: 'onPointerUp', onpointercancel: 'onPointerCancel', onpointermove: 'onPointerMove' };
const get = (scope, path) => { const p = path.trim(); return p === 'true' ? true : p === 'false' ? false : p.split('.').reduce((o, k) => (o == null ? undefined : o[k]), scope); };
const HOLE = /\{\{([^}]*)\}\}/g, ONE = /^\{\{([^}]*)\}\}$/;
const fill = (text) => { const one = text.match(ONE); if (one) return (s) => get(s, one[1]); if (!text.includes('{{')) return () => text; return (s) => text.replace(HOLE, (_, p) => { const v = get(s, p); return v == null ? '' : v; }); };
const css = (text) => { const out = {}; text.split(/;(?![^(]*\))/).forEach((d) => { const i = d.indexOf(':'); if (i < 0) return; const k = d.slice(0, i).trim(), v = d.slice(i + 1).trim(); out[k.startsWith('--') ? k : k.replace(/^-webkit-/, 'Webkit-').replace(/-([a-z])/gi, (_, c) => c.toUpperCase())] = v; }); return out; };
const kids = (node) => { const parts = [...node.childNodes].map(compile).filter(Boolean); return (s) => parts.map((p) => p(s)); };
function compile(node) {
  if (node.nodeType === 3) { const parts = node.textContent.split(/(\{\{[^}]*\}\})/).filter((x) => x !== '').map(fill); return (s) => React.createElement(React.Fragment, null, ...parts.map((p) => { const v = p(s); return typeof v === 'boolean' ? null : v; })); }
  if (node.nodeType !== 1) return null;
  const tag = node.localName;
  if (tag === 'sc-if') { const v = fill(node.getAttribute('value')), c = kids(node); return (s) => (v(s) ? React.createElement(React.Fragment, null, ...c(s)) : null); }
  if (tag === 'sc-for') { const list = fill(node.getAttribute('list')), as = node.getAttribute('as'), c = kids(node); return (s) => (list(s) || []).map((item, i) => React.createElement(React.Fragment, { key: i }, ...c({ ...s, [as]: item }))); }
  if (tag === 'dc-import') { const props = {}; for (const a of node.attributes) if (a.name !== 'name' && a.name !== 'hint-size') props[a.name] = a.value; return () => React.createElement(load(node.getAttribute('name')), props); }
  const attrs = [...node.attributes].map((a) => {
    const v = fill(a.value);
    if (a.name === 'style') return (s, p) => { p.style = css(String(v(s))); };
    const name = EVENTS[a.name] || (a.name === 'class' ? 'className' : a.name === 'tabindex' ? 'tabIndex' : a.name);
    if (a.name === 'href') return (s, p) => { p.href = String(v(s)).replace(/^([A-Za-z0-9]+)\.dc\.html$/, '#$1'); };
    return (s, p) => { p[name] = v(s); };
  });
  const c = kids(node), leaf = !node.childNodes.length;
  return (s) => { const p = {}; attrs.forEach((f) => f(s, p)); return leaf ? React.createElement(tag, p) : React.createElement(tag, p, ...c(s)); };
}
const cache = {};
function load(name) {
  if (cache[name]) return cache[name];
  const S = SCREENS[name], box = new DOMParser().parseFromString(S.html.trim(), 'text/html').body;
  const Screen = new Function('DCLogic', S.js + '\nreturn Component;')(DCLogic); Screen.prototype.__tpl = compile(box.firstElementChild); Screen.defaultProps = S.props;
  return (cache[name] = Screen);
}
const cssOf = (name, seen = new Set()) => { if (seen.has(name)) return ''; seen.add(name); const S = SCREENS[name]; return S.uses.map((n) => cssOf(n, seen)).join('\n') + S.css; };
let root;
function show() {
  const name = SCREENS[location.hash.slice(1)] ? location.hash.slice(1) : ORDER[0][1][0][0], S = SCREENS[name];
  document.getElementById('screen-css').textContent = cssOf(name);
  const stage = document.getElementById('stage'); stage.style.width = S.w + 'px'; stage.style.height = S.h + 'px';
  if (root) root.unmount(); root = ReactDOM.createRoot(stage); root.render(React.createElement(load(name)));
  document.querySelectorAll('nav a').forEach((a) => a.setAttribute('aria-current', a.hash === '#' + name ? 'page' : 'false'));
}
if (new URLSearchParams(location.search).has('bare')) document.body.classList.add('bare');
document.querySelector('nav').innerHTML = ORDER.map(([group, list]) => `<h2>${group}</h2>` + list.map(([n, t]) => `<a href="#${n}">${t}</a>`).join('')).join('');
addEventListener('hashchange', show); show();
