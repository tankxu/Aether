// 发登录验证码：Resend（poplab.ai 已经配好发信域名）。
// 本地开发设 AUTH_DEV_LOG_CODES=1 且不配 RESEND_API_KEY 时，验证码只打印到服务器日志
const FROM = process.env.AUTH_EMAIL_FROM ?? 'Aether <noreply@poplab.ai>';

// 邮件文字跟网页界面语言一致（和 App 支持的语言相同）
const TEXT = {
  'zh-Hans': { subject: 'Aether 登录验证码：{code}', intro: '你的登录验证码：', valid: '10 分钟内有效。如果不是你本人操作，忽略这封邮件即可。' },
  'zh-Hant': { subject: 'Aether 登入驗證碼：{code}', intro: '你的登入驗證碼：', valid: '10 分鐘內有效。如果不是你本人操作，忽略這封郵件即可。' },
  ja: { subject: 'Aether ログインコード：{code}', intro: 'ログインコード：', valid: '10 分間有効です。心当たりがない場合は、このメールを無視してください。' },
  ko: { subject: 'Aether 로그인 코드: {code}', intro: '로그인 코드:', valid: '10분 동안 유효합니다. 본인이 요청하지 않았다면 이 메일을 무시하세요.' },
  en: { subject: 'Your Aether login code: {code}', intro: 'Your login code:', valid: 'It expires in 10 minutes. If you didn’t request it, you can ignore this email.' },
  es: { subject: 'Tu código de acceso a Aether: {code}', intro: 'Tu código de acceso:', valid: 'Caduca en 10 minutos. Si no lo has solicitado, ignora este correo.' },
  fr: { subject: 'Votre code de connexion Aether : {code}', intro: 'Votre code de connexion :', valid: 'Il expire dans 10 minutes. Si vous n’êtes pas à l’origine de cette demande, ignorez cet e-mail.' },
};

export async function sendLoginCode(email, code, lang) {
  const t = TEXT[lang] ?? TEXT['zh-Hans'];
  if (!process.env.RESEND_API_KEY) {
    if (process.env.AUTH_DEV_LOG_CODES === '1') {
      console.log(`[auth] 验证码 ${email}: ${code}`);
      return;
    }
    throw new Error('没有配置 RESEND_API_KEY');
  }
  const res = await fetch('https://api.resend.com/emails', {
    method: 'POST',
    headers: { Authorization: `Bearer ${process.env.RESEND_API_KEY}`, 'Content-Type': 'application/json' },
    body: JSON.stringify({
      from: FROM,
      to: [email],
      subject: t.subject.replace('{code}', code),
      text: `${t.intro} ${code}\n\n${t.valid}`,
      html: html(code, t),
    }),
  });
  if (!res.ok) throw new Error(`Resend 返回 ${res.status}：${(await res.text()).slice(0, 300)}`);
}

function html(code, t) {
  return `<!doctype html><html><body style="margin:0;background:#f4f4f4;font-family:-apple-system,BlinkMacSystemFont,'Segoe UI',system-ui,sans-serif">
<table role="presentation" width="100%" cellpadding="0" cellspacing="0"><tr><td align="center" style="padding:40px 16px">
<table role="presentation" width="100%" style="max-width:440px;background:#fff;border-radius:20px;padding:32px" cellpadding="0" cellspacing="0">
<tr><td style="font-size:18px;font-weight:600;color:#0d0d0d">Aether</td></tr>
<tr><td style="padding-top:20px;font-size:15px;color:#5d5d5d">${t.intro}</td></tr>
<tr><td style="padding:14px 0 18px;font-size:34px;font-weight:700;letter-spacing:8px;color:#0d0d0d;font-family:ui-monospace,Menlo,monospace">${code}</td></tr>
<tr><td style="font-size:13px;color:#8f8f8f;line-height:1.6">${t.valid}</td></tr>
</table></td></tr></table></body></html>`;
}
