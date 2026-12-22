import { ApiError, apiFetch } from "./api.ts";
import { escapeHtml, formatDateYmd } from "./charts.ts";

interface AdminUser {
	id: string;
	username: string;
	email: string | null;
	disabled: boolean;
	mustChangePassword: boolean;
	deviceCount: number;
	agentCount: number;
	createdAt: number;
}

const ADMIN_KEY_STORAGE = "hl_admin_key";

export function mountAdminApp(
	root: HTMLElement,
	helpers: {
		toast: (msg: string) => void;
		openModal: (html: string) => void;
		closeModal: () => void;
		openConfirmModal: (
			title: string,
			desc: string,
			confirmLabel: string,
			onConfirm: () => Promise<void>,
		) => void;
		copyText: (text: string, msg: string) => void;
	},
) {
	let adminKey = sessionStorage.getItem(ADMIN_KEY_STORAGE) ?? "";
	let users: AdminUser[] = [];
	let emailAvailable = false;
	let registrationOpen = false;
	let query = "";
	let loginError = "";

	async function adminFetch<T>(
		path: string,
		init: RequestInit = {},
	): Promise<T> {
		return apiFetch<T>(path, {
			...init,
			headers: {
				...(init.headers as Record<string, string> | undefined),
				Authorization: `Bearer ${adminKey}`,
			},
		});
	}

	async function loadUsers(): Promise<boolean> {
		try {
			const res = await adminFetch<{
				users: AdminUser[];
				emailAvailable?: boolean;
				registrationOpen?: boolean;
			}>(`/admin/api/users?q=${encodeURIComponent(query)}`);
			users = res.users;
			emailAvailable = Boolean(res.emailAvailable);
			registrationOpen = Boolean(res.registrationOpen);
			loginError = "";
			return true;
		} catch (err) {
			if (
				err instanceof ApiError &&
				(err.status === 401 || err.status === 403)
			) {
				adminKey = "";
				sessionStorage.removeItem(ADMIN_KEY_STORAGE);
				loginError = err.message;
			} else {
				helpers.toast(err instanceof Error ? err.message : "加载用户列表失败");
			}
			return false;
		}
	}

	function render() {
		if (!adminKey) {
			root.innerHTML = `
				<div class="auth-wrap">
					<div class="card" style="padding:26px">
						<div style="display:flex;align-items:center;margin-bottom:18px">
							<div class="brand">
								<span class="brand-logo"><svg width="14" height="14" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.3"><path d="M12 22s8-4 8-10V5l-8-3-8 3v7c0 6 8 10 8 10z"/></svg></span>
								<span>健康透镜 管理后台</span>
							</div>
						</div>
						<h1 style="margin:0 0 4px;font-size:20px">验证管理员密钥</h1>
						<p style="margin:0 0 18px;font-size:13px;color:var(--muted)">管理后台仅用于创建和管理账号，无法查看任何用户的健康数据。</p>
						${loginError ? `<div class="error-banner">${escapeHtml(loginError)}</div>` : ""}
						<form id="admin-login-form">
							<div style="margin-bottom:18px">
								<label class="label" for="admin-key-input">管理员密钥</label>
								<input id="admin-key-input" class="input" type="password" autocomplete="current-password" required />
							</div>
							<button class="btn primary wide" type="submit">进入管理后台</button>
						</form>
					</div>
				</div>
			`;
			const form = document.getElementById("admin-login-form");
			form?.addEventListener("submit", async (e) => {
				e.preventDefault();
				const input = document.getElementById(
					"admin-key-input",
				) as HTMLInputElement;
				adminKey = input.value.trim();
				if (!adminKey) return;
				const ok = await loadUsers();
				if (ok) {
					sessionStorage.setItem(ADMIN_KEY_STORAGE, adminKey);
					helpers.toast("已进入管理后台");
				}
				render();
			});
			return;
		}

		root.innerHTML = `
			<div class="web-shell">
				<div class="web-header">
					<div class="brand">
						<span class="brand-logo"><svg width="14" height="14" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2.3"><path d="M12 22s8-4 8-10V5l-8-3-8 3v7c0 6 8 10 8 10z"/></svg></span>
						<span>健康透镜 管理后台</span>
						${
							registrationOpen
								? '<span class="badge ok">已开放外部注册</span>'
								: '<span class="badge">默认关闭公开注册</span>'
						}
					</div>
					<div style="display:flex;align-items:center;gap:12px">
						<a class="link-btn" href="/" style="text-decoration:none">返回用户台</a>
						<button class="link-btn" id="admin-logout">退出管理</button>
					</div>
				</div>

				<div style="display:flex;justify-content:space-between;align-items:center;gap:12px;flex-wrap:wrap;margin:18px 0 14px">
					<input id="admin-search" class="input" style="max-width:280px" placeholder="搜索用户名或邮箱" value="${escapeHtml(query)}" />
					<button class="btn primary" id="btn-create-user">创建用户</button>
				</div>

				<div class="list-card">
					${
						users.length
							? users
									.map(
										(u) => `
						<div class="list-row" style="flex-wrap:wrap;opacity:${u.disabled ? "0.6" : "1"}">
							<div style="flex:1;min-width:220px">
								<div style="font-weight:600;display:flex;align-items:center;gap:8px;flex-wrap:wrap">
									<span>${escapeHtml(u.username)}</span>
									${u.disabled ? '<span class="badge danger">已禁用</span>' : '<span class="badge ok">正常</span>'}
									${u.mustChangePassword ? '<span class="badge warn">待修改初始密码</span>' : ""}
								</div>
								<div style="font-size:12px;color:var(--muted);margin-top:3px" class="num">
									${escapeHtml(u.email || "未绑定邮箱")} · 已配对 ${u.deviceCount} 台设备 · 已授权 ${u.agentCount} 个 AI 应用 · 创建于 ${formatDateYmd(u.createdAt)}
								</div>
							</div>
							<div style="display:flex;gap:6px;flex-wrap:wrap">
								<button class="btn small" data-email="${escapeHtml(u.id)}">${u.email ? "修改邮箱" : "绑定邮箱"}</button>
								<button class="btn small" data-reset="${escapeHtml(u.id)}" data-name="${escapeHtml(u.username)}">重置密码</button>
								<button class="btn small" data-toggle="${escapeHtml(u.id)}" data-disabled="${u.disabled ? "1" : "0"}" data-name="${escapeHtml(u.username)}">${u.disabled ? "启用账号" : "禁用账号"}</button>
								<button class="btn small danger" data-delete="${escapeHtml(u.id)}" data-name="${escapeHtml(u.username)}">删除用户</button>
							</div>
						</div>`,
									)
									.join("")
							: '<div class="empty-box">暂无用户，点击右上角「创建用户」开始。</div>'
					}
				</div>
				<p style="font-size:12px;color:var(--muted);margin-top:12px">隐私隔离：管理员只能管理账号状态，看不到用户的健康数据、设备密钥或授权内容。</p>
			</div>
		`;

		document.getElementById("admin-logout")?.addEventListener("click", () => {
			adminKey = "";
			sessionStorage.removeItem(ADMIN_KEY_STORAGE);
			render();
		});

		const searchInput = document.getElementById(
			"admin-search",
		) as HTMLInputElement | null;
		let searchTimer: number | undefined;
		searchInput?.addEventListener("input", () => {
			query = searchInput.value.trim();
			window.clearTimeout(searchTimer);
			searchTimer = window.setTimeout(async () => {
				await loadUsers();
				render();
			}, 220);
		});

		document
			.getElementById("btn-create-user")
			?.addEventListener("click", () => {
				helpers.openModal(`
				<h3 style="margin:0 0 14px;font-size:17px">创建用户</h3>
				<form id="create-user-form">
					<div style="margin-bottom:12px">
						<label class="label" for="new-username">用户名</label>
						<input id="new-username" class="input" placeholder="例如 alice" required />
					</div>
					<div style="margin-bottom:16px">
						<label class="label" for="new-email">邮箱（可选）</label>
						<input id="new-email" class="input" type="email" placeholder="user@example.com" />
					</div>
					<div class="modal-actions">
						<button class="btn" type="button" id="cancel-create">取消</button>
						<button class="btn primary" type="submit">创建用户</button>
					</div>
				</form>
			`);
				document
					.getElementById("cancel-create")
					?.addEventListener("click", helpers.closeModal);
				document
					.getElementById("create-user-form")
					?.addEventListener("submit", async (e) => {
						e.preventDefault();
						const username = (
							document.getElementById("new-username") as HTMLInputElement
						).value.trim();
						const emailRaw = (
							document.getElementById("new-email") as HTMLInputElement
						).value.trim();
						try {
							const res = await adminFetch<{
								user: AdminUser;
								password: string;
							}>("/admin/api/users", {
								method: "POST",
								body: JSON.stringify({
									username,
									email: emailRaw || null,
								}),
							});
							await loadUsers();
							render();
							showPasswordModal(
								`已创建用户 ${res.user.username}`,
								"请复制下方初始密码并交给用户，首次登录时需修改密码。",
								res.password,
							);
						} catch (err) {
							helpers.toast(
								err instanceof Error ? err.message : "创建用户失败",
							);
						}
					});
			});

		const userMap = new Map(users.map((u) => [u.id, u]));
		for (const btn of root.querySelectorAll<HTMLButtonElement>(
			"[data-email]",
		)) {
			btn.addEventListener("click", () => {
				const target = userMap.get(btn.dataset.email ?? "");
				if (!target) return;
				const hasEmail = Boolean(target.email);
				const uses = emailAvailable ? "登录和找回密码" : "登录";
				helpers.openModal(`
					<h3 style="margin:0 0 6px;font-size:17px">${escapeHtml(`${hasEmail ? "修改" : "绑定"} ${target.username} 的邮箱`)}</h3>
					<p style="margin:0 0 14px;font-size:13px;color:var(--muted)">邮箱可用于${uses}，变更后用户需重新登录。</p>
					<form id="admin-email-form">
						<div style="margin-bottom:16px">
							<label class="label" for="admin-user-email">邮箱</label>
							<input id="admin-user-email" class="input" type="email" placeholder="name@example.com" maxlength="254" value="${escapeHtml(target.email ?? "")}" required />
						</div>
						<div class="modal-actions" style="justify-content:space-between;align-items:center">
							<div>
								${hasEmail ? '<button class="btn danger" type="button" id="admin-remove-email">解除绑定</button>' : ""}
							</div>
							<div style="display:flex;gap:8px">
								<button class="btn" type="button" id="admin-cancel-email">取消</button>
								<button class="btn primary" type="submit">${hasEmail ? "保存邮箱" : "绑定邮箱"}</button>
							</div>
						</div>
					</form>
				`);
				document
					.getElementById("admin-cancel-email")
					?.addEventListener("click", helpers.closeModal);
				document
					.getElementById("admin-remove-email")
					?.addEventListener("click", () => {
						helpers.openConfirmModal(
							"解除邮箱绑定",
							`解除后该邮箱无法用于${uses}，用户 ${target.username} 需重新登录。`,
							"解除绑定",
							async () => {
								await adminFetch(
									`/admin/api/users/${encodeURIComponent(target.id)}/email`,
									{
										method: "POST",
										body: JSON.stringify({ email: null }),
									},
								);
								await loadUsers();
								render();
								helpers.toast(`已解除 ${target.username} 的邮箱绑定`);
							},
						);
					});
				document
					.getElementById("admin-email-form")
					?.addEventListener("submit", async (e) => {
						e.preventDefault();
						const nextEmail = (
							document.getElementById("admin-user-email") as HTMLInputElement
						).value.trim();
						try {
							await adminFetch(
								`/admin/api/users/${encodeURIComponent(target.id)}/email`,
								{
									method: "POST",
									body: JSON.stringify({ email: nextEmail }),
								},
							);
							helpers.closeModal();
							await loadUsers();
							render();
							helpers.toast(`已保存 ${target.username} 的邮箱`);
						} catch (err) {
							helpers.toast(
								err instanceof Error ? err.message : "保存邮箱失败",
							);
						}
					});
			});
		}

		for (const btn of root.querySelectorAll<HTMLButtonElement>(
			"[data-reset]",
		)) {
			btn.addEventListener("click", async () => {
				const id = btn.dataset.reset ?? "";
				const name = btn.dataset.name ?? "";
				try {
					const res = await adminFetch<{ password: string }>(
						`/admin/api/users/${encodeURIComponent(id)}/reset-password`,
						{ method: "POST" },
					);
					await loadUsers();
					render();
					showPasswordModal(
						`已重置 ${name} 的密码`,
						"旧登录会话已失效，请将下方临时密码交给用户。",
						res.password,
					);
				} catch (err) {
					helpers.toast(err instanceof Error ? err.message : "重置密码失败");
				}
			});
		}

		for (const btn of root.querySelectorAll<HTMLButtonElement>(
			"[data-toggle]",
		)) {
			btn.addEventListener("click", async () => {
				const id = btn.dataset.toggle ?? "";
				const isDisabled = btn.dataset.disabled === "1";
				const name = btn.dataset.name ?? "";
				try {
					await adminFetch(
						`/admin/api/users/${encodeURIComponent(id)}/${isDisabled ? "enable" : "disable"}`,
						{ method: "POST" },
					);
					await loadUsers();
					render();
					helpers.toast(
						isDisabled ? `已启用账号 ${name}` : `已禁用账号 ${name}`,
					);
				} catch (err) {
					helpers.toast(err instanceof Error ? err.message : "更新状态失败");
				}
			});
		}

		for (const btn of root.querySelectorAll<HTMLButtonElement>(
			"[data-delete]",
		)) {
			btn.addEventListener("click", () => {
				const id = btn.dataset.delete ?? "";
				const name = btn.dataset.name ?? "";
				helpers.openConfirmModal(
					"删除用户",
					`删除后无法恢复，用户 ${name} 的全部健康数据、已配对设备和 AI 授权都会立即清除。`,
					"删除用户",
					async () => {
						await adminFetch(
							`/admin/api/users/${encodeURIComponent(id)}/delete`,
							{
								method: "POST",
								body: JSON.stringify({ confirm: true }),
							},
						);
						await loadUsers();
						render();
						helpers.toast(`已删除用户 ${name}`);
					},
				);
			});
		}
	}

	function showPasswordModal(title: string, desc: string, password: string) {
		helpers.openModal(`
			<h3 style="margin:0 0 8px;font-size:17px">${escapeHtml(title)}</h3>
			<p style="margin:0 0 14px;font-size:13px;color:var(--muted)">${escapeHtml(desc)}</p>
			<div class="copy-row">
				<code id="generated-pw">${escapeHtml(password)}</code>
				<button class="btn primary" id="copy-pw">复制密码</button>
			</div>
			<div class="modal-actions">
				<button class="btn" id="close-pw">关闭窗口</button>
			</div>
		`);
		document.getElementById("copy-pw")?.addEventListener("click", () => {
			helpers.copyText(password, "已复制初始密码");
		});
		document
			.getElementById("close-pw")
			?.addEventListener("click", helpers.closeModal);
	}

	if (adminKey) {
		void loadUsers().then(render);
	} else {
		render();
	}
}
