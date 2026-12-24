// Turns stored question text into DOM nodes: plain text, code, math, chemistry.

// Questions and answers may contain the escapes \n, \t and \\; LaTeX between
// \( \) or \[ \] is left alone. Same rule as unescape() in quiz-runner.sh.
export function unescape(text) {
  return text.replace(/\\\([\s\S]*?\\\)|\\\[[\s\S]*?\\\]|\\[nt\\]/g, m =>
    m === '\\n' ? '\n' : m === '\\t' ? '\t' : m === '\\\\' ? '\\' : m);
}

// Explanations are typed with line breaks at arbitrary places: join lines, but
// keep blank lines, indented lines and list items (reflow in quiz-runner.sh).
export function reflow(text) {
  const out = [];
  let buf = '';
  const flush = () => { if (buf) out.push(buf); buf = ''; };
  for (const line of text.split('\n')) {
    if (/^[ \t]*$/.test(line)) { flush(); out.push(''); }
    else if (/^[ \t]/.test(line)) { flush(); out.push(line); }
    else if (/^([-*+]|[0-9]+[.)])[ \t]/.test(line)) { flush(); buf = line; }
    else buf = buf ? `${buf} ${line}` : line;
  }
  flush();
  return out.join('\n');
}

export function split(text) {
  // displayed math and code blocks bring their own spacing, so the space
  // around them is dropped
  const pattern = /\\\(([\s\S]*?)\\\)|\s*\\\[([\s\S]*?)\\\]\s*|\n*```(?:[a-z]*\n)?([\s\S]*?)```\n*|`([^`\n]+)`/g;
  const parts = [];
  let end = 0;
  for (const m of text.matchAll(pattern)) {
    if (m.index > end) parts.push({ type: 'text', value: text.slice(end, m.index) });
    const i = [1, 2, 3, 4].find(n => m[n] !== undefined);
    parts.push({ type: ['math', 'display', 'block', 'code'][i - 1], value: m[i] });
    end = m.index + m[0].length;
  }
  if (end < text.length) parts.push({ type: 'text', value: text.slice(end) });
  return parts;
}

export const isRtl = text => /^[^A-Za-z\u0590-\u08ff]*[\u0590-\u08ff]/.test(text);

// fullSize: fractions, sums and integrals inside a line get their full height
export function render(el, text, { fullSize = false } = {}) {
  const parts = split(text);
  el.replaceChildren(...parts.map(({ type, value }, i) => {
    if (type === 'text') return document.createTextNode(value);
    if (type === 'code' || type === 'block') {
      const code = document.createElement('code');
      code.className = type === 'block' ? 'block' : '';
      code.dir = 'ltr';
      code.textContent = value.replace(/\n$/, '');
      return code;
    }
    const span = document.createElement('span');
    span.className = type;
    span.dir = 'ltr';
    // invalid LaTeX is shown in red as typed instead of hiding the question
    katex.render(fullSize && type === 'math' ? `\\displaystyle ${value}` : value, span, {
      displayMode: type === 'display', throwOnError: false, strict: 'ignore',
    });
    // keep punctuation on the same line as the formula before it
    const after = parts[i + 1];
    const mark = type === 'math' && after?.type === 'text' && after.value.match(/^[.,;:?!)\]]+/)?.[0];
    if (!mark) return span;
    after.value = after.value.slice(mark.length);
    const unit = document.createElement('span');
    unit.className = 'unit';
    unit.append(span, mark);
    return unit;
  }));
  return el;
}
