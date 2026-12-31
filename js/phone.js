// Shared Indian mobile normalization for duplicate checks.
// Displayed lead phones stay as stored; comparisons use the last 10 digits.
(function (root) {
  function normalizePhone(raw) {
    let d = String(raw || '').replace(/\D/g, '');
    if (!d) return '';
    if (d.length === 12 && d.startsWith('91')) d = d.slice(2);
    if (d.length === 11 && d.startsWith('0')) d = d.slice(1);
    if (d.length > 10) d = d.slice(-10);
    if (d.length === 12 && d.startsWith('91')) d = d.slice(2);
    if (d.length === 11 && d.startsWith('0')) d = d.slice(1);
    return d;
  }

  root.normalizePhone = normalizePhone;
  if (typeof module !== 'undefined' && module.exports) module.exports = { normalizePhone };
})(typeof window !== 'undefined' ? window : globalThis);
