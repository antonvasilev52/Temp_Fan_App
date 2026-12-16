import SwiftUI

/// Two screens inside one popover; the detail screen is a simple state
/// change, not a navigation framework (spec section 9).
struct ContentView: View {
    @ObservedObject var viewModel: MonitorViewModel

    var body: some View {
        ZStack {
            switch viewModel.screen {
            case .list:
                ListView(viewModel: viewModel)
                    .transition(.opacity)
            case .detail(let series):
                DetailView(viewModel: viewModel, series: series)
                    .transition(
                        .asymmetric(
                            insertion: .move(edge: .trailing).combined(with: .opacity),
                            removal: .move(edge: .trailing).combined(with: .opacity)
                        )
                    )
            }
        }
        .animation(.easeInOut(duration: 0.18), value: viewModel.screen)
        // Fixed popover size (spec section 9): about 360 x 440 pt.
        .frame(width: 360, height: 440)
    }
}
