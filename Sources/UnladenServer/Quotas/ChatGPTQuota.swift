// A ChatGPT plan: OpenAI tells its usage only on chatgpt.com.

@_spi(Wire) import UnladenCore

struct ChatGPTQuota: QuotaSource {
    func read(into quota: inout AccountQuota, secret: String, gateway: Gateway) async throws {
        quota.plan = gateway.signIns.credentials(provider: quota.provider, account: quota.account)?.plan
        quota.error = "OpenAI shows this plan's usage only on its own site."
        quota.seeAt = "https://chatgpt.com/codex/settings/usage"
    }
}
