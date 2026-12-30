import assert from "node:assert/strict";
import test from "node:test";

import {
	CallyDatePicker,
	createTotpSetupToolsHook,
	QuotaReserve,
} from "./browser_tools.mjs";

const qrFixture = (dataset = {}) => {
	const attrs = {};
	let replacement;
	const target = {
		dataset: {},
		innerHTML: "",
		querySelector: () => ({
			setAttribute: (name, value) => {
				attrs[name] = value;
			},
		}),
		replaceWith: (element) => {
			replacement = element;
		},
	};
	const context = {
		el: {
			dataset: { otpauthUri: "otpauth://totp/synthetic-only", ...dataset },
			querySelector: () => target,
			ownerDocument: { createElement: (tagName) => ({ tagName }) },
		},
	};
	return { attrs, context, target, replacement: () => replacement };
};

test("TOTP QR accessible label keeps English fallback and accepts translated data label", () => {
	for (const [dataset, expected] of [
		[{}, "Authenticator app QR code"],
		[{ qrLabel: "身份验证器应用二维码" }, "身份验证器应用二维码"],
	]) {
		const f = qrFixture(dataset);
		const hook = createTotpSetupToolsHook(() => '<svg fill="black"></svg>');
		hook.renderQr.call(f.context);
		assert.equal(f.attrs["aria-label"], expected);
		assert.equal(f.attrs.role, "img");
		assert.equal(f.attrs.width, "176");
		assert.match(f.target.innerHTML, /#0e0e0e/);
	}
});

test("TOTP QR failure renders translated text as text rather than HTML", () => {
	for (const [dataset, expected] of [
		[{}, "QR code could not be rendered"],
		[{ qrErrorLabel: "无法显示二维码 <重试>" }, "无法显示二维码 <重试>"],
	]) {
		const f = qrFixture(dataset);
		const hook = createTotpSetupToolsHook(() => {
			throw new Error("synthetic render failure");
		});
		hook.renderQr.call(f.context);
		assert.equal(f.replacement().tagName, "p");
		assert.equal(f.replacement().textContent, expected);
		assert.equal(f.replacement().innerHTML, undefined);
	}
});

test("calendar preserves English numeric dates and formats Chinese with its server locale", () => {
	for (const [locale, placeholder, expected] of [
		[undefined, undefined, "dd/mm/yyyy"],
		["zh-CN", "日/月/年", "日/月/年"],
	]) {
		const label = { textContent: "" };
		const context = {
			el: { dataset: { locale, placeholder } },
			input: { value: "" },
			calendar: { value: "" },
			label,
			formatDate: CallyDatePicker.formatDate,
		};
		CallyDatePicker.sync.call(context);
		assert.equal(label.textContent, expected);
		context.input.value = "2026-10-30";
		CallyDatePicker.sync.call(context);
		const formatted = new Intl.DateTimeFormat(locale || "en-GB", {
			day: "2-digit",
			month: "2-digit",
			year: "numeric",
		}).format(new Date(2026, 9, 30));
		assert.equal(label.textContent, formatted);
		assert.equal(context.calendar.value, "2026-10-30");
		if (!locale) assert.equal(label.textContent, "30/10/2026");
	}
});

test("reserve slider reads the current thumb, survives patches and unregisters", () => {
	const values = {};
	const output = {};
	const input = {
		value: "20",
		setAttribute: (name, value) => {
			values[name] = value;
		},
	};
	const el = Object.assign(new EventTarget(), {
		dataset: { off: "Off" },
		querySelector: (selector) => (selector === "input" ? input : output),
	});
	const hook = { ...QuotaReserve, el };
	hook.mounted();
	assert.equal(output.value, "20%");
	assert.equal(values["aria-valuetext"], "20%");
	input.value = "99";
	el.dispatchEvent(new Event("input"));
	assert.equal(output.value, "99%");
	input.value = "0";
	el.dataset.off = "未启用";
	hook.updated();
	assert.equal(values["aria-valuetext"], "未启用");
	assert.equal(output.value, "未启用");
	hook.destroyed();
	input.value = "75";
	el.dispatchEvent(new Event("input"));
	assert.equal(output.value, "未启用");
});
