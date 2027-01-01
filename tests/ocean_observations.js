const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');

const name = process.argv[2] || 'ocean';
const html = fs.readFileSync(path.join(__dirname, '../webfrontend/html/' + name + '.theme.html'), 'utf8');
const scripts = [...html.matchAll(/<script>([\s\S]*?)<\/script>/g)].map((match) => match[1]);
scripts.forEach((script) => new Function(script));
const history = scripts[1].split('// OCEAN HISTORY\n')[1].split('// END OCEAN HISTORY')[0];
const daily = scripts[1].slice(scripts[1].indexOf('function temperatureColor('), scripts[1].indexOf('// ===== SELECT HOUR ====='));
const german = JSON.parse(fs.readFileSync(path.join(__dirname, '../webfrontend/html/lang-de.json'), 'utf8')).theme;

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
  hour('2026-10-25T14:00:00+01:00', undefined, undefined, 0.5),
  hour('2026-10-25T15:00:00+01:00'),
  hour('2026-10-26T00:00:00+01:00')
];

function getTheme(search, status = 200, at = current) {
  const requested = [], warnings = [];
  const files = {
    'current.json': { current: { time: { ...time(at), timezone }, temperature: { air: 8 }, precipitation: { rain1hr: 2 } } },
    'hourlyforecast.json': { hourlyforecast: forecast },
    'dailyforecast.json': { dailyforecast: [] },
    'hourlyobservations.json': { recorder: {}, hourlyobservations: hourly },
    'dailyobservations.json': { recorder: {}, dailyobservations: [
      { time: time('2026-10-24T00:00:00+02:00'), hours: 24, modelHours: 0, sunrise: '07:57', sunset: '18:08' }] },
    'lang-en.json': {},
    'icons/naturalistic/icon_mapping.json': {}
  };
  class Clock extends Date {
    constructor(...args) { super(...(args.length ? args : [at])); }
    static now() { return Date.parse(at); }
  }
  const el = { style: {}, parentElement: { clientWidth: 720 }, removeAttribute() {}, classList: { remove() {} }, closest: () => null };
  const svg = { ...el, setAttribute() {}, querySelectorAll: () => [], querySelector: () => ({}) };
  const dailyList = { appendChild(row) { this.row = row; } };
  const setup = new Function('fetch', 'console', 'document', 'location', 'Date', 'getComputedStyle', 'lucide', scripts[0] + daily + history + `
    renderAll = function () {
      if (oceanHistory) oceanHistory.prepare(buildNowEntry(liveData.current, 'Now'));
    };
    return {
      load: loadAllData,
      getHours: () => ({ today: hourlyTodayRendered, tomorrow: hourlyTomorrowRendered }),
      renderToday: (entries = hourlyTodayRendered) => {
        oceanHistory.renderChart('tempChartHeute', entries);
        return document.getElementById('tempChartHeute').innerHTML;
      },
      setPrecipitation: (mode) => { chartPrecipMode.tempChartHeute = mode; },
      getYesterday: () => oceanHistory.getYesterday(),
      decorateCard: (card, hour) => oceanHistory.decorateCard(card, hour),
      footer: (current, hourly, daily, theme) => {
        processCurrentEnvelope(current);
        processHourlyEnvelope(hourly);
        processDailyEnvelope(daily);
        return oceanFooter(oceanProviders, theme);
      },
      calendar: oceanCalendar, rows: oceanHistoryRows, pastDays: oceanPastDays,
      dayWeather: (entry, lang) => { liveData.lang = lang; return oceanDayWeather(entry); },
      dayDetails: (entry) => oceanDayDetails(entry).map(([key, , , color, value, unit]) => [key, color, value + unit]),
      forecastDetailLabels: (entry, lang) => {
        liveData.lang = { theme: lang };
        renderDaily('dailyList', [entry]);
        return [...document.getElementById('dailyList').row.innerHTML.matchAll(/class="drow-detail-label">([^<]+)/g)]
          .map((match) => match[1]);
      }
    };`);
  const theme = setup(async (url) => {
    const file = url.slice(2);
    requested.push(file);
    const responseStatus = file.endsWith('observations.json') ? status : 200;
    assert.ok(Object.hasOwn(files, file), 'unexpected request: ' + url);
    return { status: responseStatus, ok: responseStatus === 200, url, json: async () => files[file] };
  }, { warn: (...args) => warnings.push(args) },
  { getElementById: (id) => ({ tempChartHeute: svg, dailyList }[id] || el), querySelector: () => el, createElement: () => ({ setAttribute() {} }) },
  { search }, Clock, () => ({ getPropertyValue: () => '' }), { createIcons() {} });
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
    ['Now', undefined], ['14:00', 'forecast'], ['15:00', 'forecast']
  ]);
  assert.equal(today[0].rainAmount, null);
  assert.equal(today[1].rainAmount, 0);
  const cardLines = [];
  combined.decorateCard({ classList: { add() {} }, querySelector: () => ({ style: {}, remove() {} }),
    appendChild: (line) => cardLines.push(line.textContent) }, today[1]);
  assert.deepEqual(cardLines, ['0 mm', 'Model value']);
  assert.deepEqual(tomorrow.map((entry) => entry.label), ['00:00']);
  const chart = combined.renderToday();
  assert.equal(today.find((entry) => entry.isNow).rainAmount, 2, 'Now still has rain for the detail view');
  assert.equal([...chart.matchAll(/<rect [^>]+>/g)].length, 1, 'only the forecast rain bar is plotted');
  assert.match(chart, />1mm<\/text>/, 'the rain scale only uses plotted hours');
  assert.doesNotMatch(chart, />2mm<\/text>/);
  const forecastDots = [...chart.matchAll(/<circle class="chart-dot forecast"[^>]*>/g)];
  assert.equal(forecastDots.length, 2);
  for (const [dot] of forecastDots) {
    assert.match(dot, /fill="hsl/);
    assert.doesNotMatch(dot, /stroke-dasharray/);
  }
  assert.match(chart, /class="history-line forecast"[^>]*stroke-dasharray="6 4"/);
  assert.match(chart, /class="history-line model"[^>]*stroke-dasharray="1 4"/);
  assert.doesNotMatch(combined.renderToday(today.filter((entry) => entry.label !== '12:00')), /class="history-line model"/);
  const now = today.find((entry) => entry.isNow);
  assert.equal(now.at, Date.parse('2026-10-25T13:00:00+01:00'), 'Now stands at the last full hour');
  const lines = (svg) => [...svg.matchAll(/<line x1="([\d.]+)"[^>]*? x2="([\d.]+)"[^>]*class="history-line/g)];
  const last = { ...today.at(-1), at: Date.parse('2026-10-25T23:00:00+01:00') };
  assert.equal(Number(lines(combined.renderToday([...today, last])).at(-1)[2]), 720 - 68, 'the line ends at midnight');
  assert.equal(lines(chart).length, 3, 'no line to midnight if hours are missing before');
  const rainy = today.map((entry) => entry.label === '12:00' ? { ...entry, rainAmount: 0.3 } : entry);
  combined.setPrecipitation('prob');
  const probability = combined.renderToday(rainy);
  assert.equal([...probability.matchAll(/<rect [^>]*height="124"/g)].length, 1, 'rain that has fallen: 100 %');
  assert.equal([...probability.matchAll(/<rect /g)].length, 1, 'no bar for 0 mm');
  assert.equal(combined.getYesterday().sunrise, '07:57', 'sun times of yesterday');
  const observations = getTheme('?data=observations');
  await observations.load();
  assert.ok(observations.requested.includes('dailyobservations.json'));
  assert.ok(!observations.requested.some((file) => file.endsWith('forecast.json')));
  assert.deepEqual(observations.getHours().today.map((entry) => entry.label),
    ['02:00 UTC+02:00', '02:00 UTC+01:00', '12:00', 'Now']);
  for (const status of [403, 404, 500]) {
    const missing = getTheme('?data=both', status);
    await missing.load();
    assert.deepEqual(missing.getHours().today.map((entry) => entry.label), ['Now', '14:00', '15:00']);
    assert.equal(missing.warnings.length, status === 500 ? 2 : 0);
  }
  const afterRollover = getTheme('?data=both', 200, '2026-10-25T14:00:00+01:00');
  await afterRollover.load();
  assert.deepEqual(afterRollover.getHours().today.slice(-3).map((entry) => [entry.label, entry.source]),
    [['13:00', 'measured'], ['Now', undefined], ['15:00', 'forecast']]);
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

  // Weather of a day in the language of the theme, otherwise as recorded
  const rainyDay = { weatherCode: { weather4lox: 'overcast_rain_1', description: 'Recorded text' } };
  assert.deepEqual(combined.dayWeather(rainyDay, { weather_descriptions: { overcast_rain_1: 'Leichter Regen' } }),
    ['overcast_rain_1', 'Leichter Regen']);
  assert.deepEqual(combined.dayWeather(rainyDay, {}), ['overcast_rain_1', 'Recorded text']);
  assert.deepEqual(combined.dayWeather({ weatherCode: { weather4lox: 'clear' } },
    { weather_descriptions: { clear: 'Sonnig, Klar', clear_day: 'Sonnig' } }), ['clear', 'Sonnig']);
  assert.deepEqual(combined.dayWeather({}, {}), [undefined, ''], 'recorded before the weather code was added');
  // Snow is only shown for days with frost
  const cold = { temperature: { min: { air: -0.1 }, avg: 1 }, precipitation: { rainHigh: 2, snowHigh: 0.5 } };
  assert.deepEqual(combined.dayDetails(cold), [['average_temperature', 'emerald', '1 °C'],
    ['precipitation', 'sky', '2 mm'], ['snow', 'text-primary', '0.5 cm']]);
  for (const air of [0, 3, null]) {
    assert.ok(!combined.dayDetails({ ...cold, temperature: { min: { air } } }).some(([key]) => key === 'snow'));
  }
  const observedLabels = combined.dayDetails({
    ...cold, sunrise: '07:57', sunset: '18:08', wind: { avg: { speed: 10 }, max: { gust: 20 } },
    humidity: { avg: 75 }, pressure: 1015, dewpoint: -2, cloudCover: 80, uvIndex: 1
  }).map(([key]) => german[key]).filter((label) => label !== german.average_temperature);
  const forecastLabels = combined.forecastDetailLabels({
    low: -1, high: 3, sunrise: '07:57', sunset: '18:08', rainAmount: 2, rainProb: 50, snow: 0.5,
    wind: 10, windGust: 20, humidity: 75, pressure: 1015, dewpoint: -2, visibility: 8, clouds: 80, uvi: 1
  }, german);
  assert.ok(forecastLabels.includes(german.visibility), 'visibility remains in the forecast');
  assert.deepEqual(forecastLabels.filter((label) => label !== german.visibility), observedLabels,
    'the daily forecast shows shared weather details in the same order as observations');
  assert.equal(german.snow, 'Schnee');
  assert.equal(german.unit_hours, 'h');

  const meteo = { openmeteo: { role: 'primary', grabberLabel: 'Open-Meteo' } };
  const wu = { wunderground: { role: 'nearbyStation', stationName: 'Teststation', stationID: 'ITEST1' } };
  const local = {
    foshk: { role: 'localStation', grabberScript: 'grabber_foshk2.pl' },
    loxone: { role: 'localStation', grabberScript: 'grabber_loxone.pl' }
  };
  const alternate = { brightsky: { role: 'primary', grabberLabel: 'Bright Sky' } };
  const poweredBy = 'Weather4Lox • Powered by Open-Meteo';
  assert.equal(combined.footer(meteo, meteo, meteo, german), poweredBy);
  assert.equal(combined.footer({ ...meteo, ...wu }, meteo, meteo, german),
    poweredBy + ' • verbessert durch WU PWS (Teststation)');
  assert.equal(combined.footer({ ...meteo, ...local }, meteo, meteo, german),
    poweredBy + ' • verbessert durch eine eigene Wetterstation (FOSHK/Loxone)');
  assert.equal(combined.footer({ ...meteo, ...wu, ...local }, alternate, alternate, german),
    poweredBy + ' • verbessert durch WU PWS (Teststation) und eine eigene Wetterstation (FOSHK/Loxone) • Vorhersage: Bright Sky');
  assert.equal(combined.footer({ ...meteo, wunderground: { ...wu.wunderground, stationName: '' } },
    meteo, meteo, german), poweredBy + ' • verbessert durch WU PWS (ITEST1)');
  assert.equal(combined.footer({ airQuality: { role: 'airQuality', grabberLabel: 'AQ' } }, {}, {}, german), 'Weather4Lox');
}

run().catch((error) => { console.error(error); process.exitCode = 1; });
