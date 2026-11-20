#ifndef RUNNER_BROWSER_LOGIN_FIELDS_H_
#define RUNNER_BROWSER_LOGIN_FIELDS_H_

// Shared by the isolated login detector and the explicit fill action.
inline constexpr char kFindLoginUsername[] = R"JS(
const findLoginUsername = (password, root, usable, requireValue) => {
  const signals = field => [field.name, field.id, field.placeholder,
    field.getAttribute('aria-label'),
    ...Array.from(field.labels || [], label => label.textContent)].join(' ');
  const inputs = password.form ? password.form.elements : root.querySelectorAll('input');
  const fields = Array.from(inputs).filter(field =>
    field instanceof HTMLInputElement && field.form === password.form &&
    ['text', 'email', 'tel', 'number'].includes(field.type) && usable(field) &&
    (!requireValue || field.value) &&
    (field.compareDocumentPosition(password) & Node.DOCUMENT_POSITION_FOLLOWING) &&
    !field.autocomplete.split(' ').includes('one-time-code') &&
    !/(captcha|verify.?code|verification.?code|one.?time|\botp\b|\u9a8c\u8bc1\u7801)/i.test(signals(field)));
  const explicit = fields.filter(field => field.autocomplete.split(' ').includes('username'));
  if (explicit.length) return explicit.length === 1 ? explicit[0] : null;
  const named = fields.filter(field =>
    /(user.?name|\buser\b|login|account|email|\u7528\u6237\u540d|\u8d26[\u53f7\u6237]|\u5e10\u53f7|\u624b\u673a\u53f7)/i.test(signals(field)));
  if (named.length) return named.length === 1 ? named[0] : null;
  return fields.length === 1 ? fields[0] : null;
};
)JS";

#endif  // RUNNER_BROWSER_LOGIN_FIELDS_H_
