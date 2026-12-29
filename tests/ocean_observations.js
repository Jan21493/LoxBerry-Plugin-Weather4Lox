const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');

const html = fs.readFileSync(path.join(__dirname, '../webfrontend/html/ocean.theme.html'), 'utf8');
const scripts = [...html.matchAll(/<script>([\s\S]*?)<\/script>/g)].map((match) => match[1]);
scripts.forEach((script) => new Function(script));
const history = scripts[1].split('// OCEAN HISTORY\n')[1].split('// END OCEAN HISTORY')[0];

const current = '2026-10-25T13:40:00+01:00';
const timezone = 'Europe/Berlin';
const time = (datetime) => ({ datetime, epoch: Date.parse(datetime) / 1000 });
const hour = (datetime, source, age, rainHigh = null) => ({
  hour: age, time: time(datetime), source, temperature: { air: 8 },
  precipitation: { rainHigh }
});
const hourly = [
  hour('2026-10-25T13:00:00+01:00', 'measured', 0),
  hour('2026-10-25T12:00:00+01:00', 'model', 1),
  hour('2026-10-25T02:00:00+01:00', 'model', 11, 0),
  hour('2026-10-25T02:00:00+02:00', 'measured', 12),
  hour('2026-10-24T23:00:00+02:00', 'measured', 15)
];
const forecast = [
  hour('2026-10-25T12:00:00+01:00'),
  hour('2026-10-25T14:00:00+01:00'),
  hour('2026-10-26T00:00:00+01:00')
];

function getTheme(search, status = 200, at = current) {
  const requested = [], warnings = [];
  const files = {
    'current.json': { current: { time: { ...time(at), timezone }, temperature: { air: 8 } } },
    'hourlyforecast.json': { hourlyforecast: forecast },
    'dailyforecast.json': { dailyforecast: [] },
    'hourlyobservations.json': { recorder: {}, hourlyobservations: hourly },
    'dailyobservations.json': { recorder: {}, dailyobservations: [] },
    'lang-en.json': {},
    'icons/naturalistic/icon_mapping.json': {}
  };
  class Clock extends Date {
    constructor(...args) { super(...(args.length ? args : [at])); }
    static now() { return Date.parse(at); }
  }
  const el = { style: {}, parentElement: {}, removeAttribute() {}, classList: { remove() {} } };
  const setup = new Function('fetch', 'console', 'document', 'location', 'Date', scripts[0] + history + `
    renderAll = function () {
      if (oceanHistory) oceanHistory.prepare(buildNowEntry(liveData.current, 'Now'));
    };
    return {
      load: loadAllData,
      getHours: () => ({ today: hourlyTodayRendered, tomorrow: hourlyTomorrowRendered }),
      calendar: oceanCalendar, rows: oceanHistoryRows, pastDays: oceanPastDays
    };`);
  const theme = setup(async (url) => {
    const file = url.slice(2);
    requested.push(file);
    const responseStatus = file.endsWith('observations.json') ? status : 200;
    assert.ok(Object.hasOwn(files, file), 'unexpected request: ' + url);
    return { status: responseStatus, ok: responseStatus === 200, url, json: async () => files[file] };
  }, { warn: (...args) => warnings.push(args) },
  { getElementById: () => el, querySelector: () => el }, { search }, Clock);
  return { ...theme, requested, warnings };
}

async function run() {
  for (const search of ['', '?data=forecast', '?data=unknown']) {
    const theme = getTheme(search);
    await theme.load();
    assert.ok(theme.requested.includes('hourlyforecast.json'));
    assert.ok(!theme.requested.some((file) => file.endsWith('observations.json')));
    assert.equal(theme.warnings.length, search.endsWith('unknown') ? 1 : 0);
  }
  const combined = getTheme('?data=both');
  await combined.load();
  const { today, tomorrow } = combined.getHours();
  assert.deepEqual(today.map((entry) => [entry.label, entry.source]), [
    ['02:00 UTC+02:00', 'measured'], ['02:00 UTC+01:00', 'model'], ['12:00', 'model'],
    ['Now', undefined], ['14:00', 'forecast']
  ]);
  assert.equal(today[0].rainAmount, null);
  assert.equal(today[1].rainAmount, 0);
  assert.deepEqual(tomorrow.map((entry) => entry.label), ['00:00']);
  const observations = getTheme('?data=observations');
  await observations.load();
  assert.ok(observations.requested.includes('dailyobservations.json'));
  assert.ok(!observations.requested.some((file) => file.endsWith('forecast.json')));
  assert.deepEqual(observations.getHours().today.map((entry) => entry.label),
    ['02:00 UTC+02:00', '02:00 UTC+01:00', '12:00', 'Now']);
  for (const status of [404, 500]) {
    const missing = getTheme('?data=both', status);
    await missing.load();
    assert.deepEqual(missing.getHours().today.map((entry) => entry.label), ['Now', '14:00']);
    assert.equal(missing.warnings.length, status === 500 ? 2 : 0);
  }
  const midnight = getTheme('?data=both', 200, '2026-10-26T00:15:00+01:00');
  await midnight.load();
  assert.deepEqual(midnight.getHours().today.map((entry) => entry.label), ['Now']);
  const { start } = combined.calendar(timezone);
  for (const [first, next, length] of [
    ['2026-03-29', '2026-03-30', 23], ['2026-10-25', '2026-10-26', 25]
  ]) {
    assert.equal((start(next) - start(first)) / 3600000, length);
  }
  assert.throws(() => combined.rows({ hourlyobservations: hourly }, 'hourlyobservations'), /Invalid recorder envelope/);
  assert.throws(() => combined.rows({ recorder: {}, hourlyobservations: [{ ...hourly[0], source: null }] },
    'hourlyobservations'), /Invalid recorder row/);
  const dailyRows = [
    { time: time('2026-10-22T00:00:00+02:00'), hours: 24, modelHours: 24 },
    { time: time('2026-10-25T00:00:00+02:00'), hours: 14, modelHours: 2 },
    { time: time('2026-10-24T00:00:00+02:00'), hours: 20, modelHours: 3 },
    { time: time('2026-09-10T00:00:00+02:00'), hours: 24, modelHours: 0 }
  ];
  assert.deepEqual(combined.pastDays(combined.rows({ recorder: {}, dailyobservations: dailyRows },
    'dailyobservations'), '2026-10-25').map(([date, row]) => [date, row.hours, row.modelHours]),
  [['2026-10-24', 20, 3], ['2026-10-22', 24, 24]]);
}

run().catch((error) => { console.error(error); process.exitCode = 1; });
