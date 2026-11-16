import SwiftUI

/// The Account section: one row set per `AccountState`. Sign-in, the plan pages, and sign-out
/// use the network; the rows only show what the model has loaded.
struct AccountSettings: View {
  @ObservedObject var model: AppModel

  var body: some View {
    switch model.account {
    case .signedOut(let problem):
      Text("Cloud captions need a Doot account. On-device captions are free and need no account.")
      if let problem { warning(problem) }
      Button("Sign in with Google", action: model.signIn)
        .frame(minHeight: 44)
    case .signingIn:
      progress("Finish the sign-in in the Google window.")
    case .signedIn(_, .loading):
      progress("Loading your account…")
      signOutButton
    case .signedIn(_, .failed(let message)):
      warning("Could not load your account. \(message)")
      HStack {
        Button("Try Again", action: model.refreshAccount)
        signOutButton
      }
      .frame(minHeight: 44)
    case .signedIn(_, .loaded(let account)):
      loaded(account)
    }
  }

  @ViewBuilder private func loaded(_ account: Account) -> some View {
    LabeledContent("Signed in as", value: account.email)
      .textSelection(.enabled)
    LabeledContent("Plan", value: account.planName)
    LabeledContent("Minutes", value: account.minutesText)
    if let period = account.periodText { note(period) }
    if account.hasPlan, account.status == .pastDue {
      warning("The last payment failed. Update the payment method in Manage Plan.")
    }
    switch account.access {
    case .minutesUsedUp: warning("The minutes of this period are used up.")
    case .noPlan: if account.offersPlans { note("Choose a plan to use cloud captions.") }
    case .ok: if let limit = account.limitNote { warning(limit) }
    }
    if account.offersPlans {
      ForEach(account.plans) { plan in
        LabeledContent {
          Button("Choose") { model.buyPlan(plan) }
            .accessibilityLabel("Choose \(plan.name)")
        } label: {
          Text(plan.name)
          Text(["\(plan.minutes) minutes", plan.price].compactMap { $0 }.joined(separator: " · "))
        }
        .frame(minHeight: 44)
      }
      note("Payment opens in your browser.")
    }
    HStack {
      if account.hasPlan {
        Button("Manage Plan", action: model.managePlan)
          .help("Change or cancel the plan, or update the payment method, in your browser.")
      }
      signOutButton
    }
    .frame(minHeight: 44)
  }

  private var signOutButton: some View {
    Button("Sign Out", action: model.signOut)
  }

  private func progress(_ text: String) -> some View {
    HStack(spacing: 8) {
      ProgressView().controlSize(.small)
      Text(text).foregroundStyle(.secondary)
    }
    .accessibilityElement(children: .combine)
  }

  private func warning(_ text: String) -> some View {
    Label(text, systemImage: "exclamationmark.triangle")
      .foregroundStyle(DootStyle.warning)
      .textSelection(.enabled)
  }

  private func note(_ text: String) -> some View {
    Text(text).font(.caption).foregroundStyle(.secondary)
  }
}
