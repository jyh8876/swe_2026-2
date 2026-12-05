// Vinylo reports and feedback → this Google Sheet. Paste into the Sheet's Extensions → Apps Script,
// set SECRET below, then Deploy → New deployment → Web app (Execute as: Me, Who has access: Anyone).
// The server (server/aws) posts each report here as JSON with the same secret; others are ignored.
// The web app URL and the secret go to the server as "url|secret" (deploy.env SHEET_WEBHOOK_FILE).

const SECRET = 'PUT-A-LONG-RANDOM-SECRET-HERE';

const COLUMNS = [
  'createdAt', 'kind', 'reason', 'category', 'title', 'artist', 'lineIndex', 'lines', 'comment', 'message', 'email',
  'engine', 'model', 'targetLanguage', 'lrclibId', 'duration', 'source', 'appVersion', 'platform', 'userId', 'id', 'status',
];

function doPost(e) {
  const body = JSON.parse(e.postData.contents || '{}');
  if (body.secret !== SECRET) return ContentService.createTextOutput('forbidden');
  const sheet = SpreadsheetApp.getActiveSpreadsheet().getSheets()[0];
  if (sheet.getLastRow() === 0) sheet.appendRow(COLUMNS);
  if (body.lines) {
    // [{index, original, translation}] → "3: original → translation" per line.
    body.lines = JSON.parse(body.lines).map((l) => `${l.index + 1}: ${l.original}${l.translation ? ` → ${l.translation}` : ''}`).join('\n');
  }
  sheet.appendRow(COLUMNS.map((c) => (body[c] == null ? '' : body[c])));
  return ContentService.createTextOutput('ok');
}
