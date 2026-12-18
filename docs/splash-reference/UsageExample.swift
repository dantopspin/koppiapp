//
//  ContentView.swift
//  ASplashScreen
//
//  Created by Balaji Venkatesh on 14/10/26.
//

import SwiftUI
import AuthenticationServices

struct ContentView: View {
    @AppStorage("isOnBoardingCompleted") private var isOnBoardingComplete: Bool = false
    var body: some View {
        NavigationStack {
            List {
                Section("Usage") {
                    Text(
                    """
                    .launchScreen(config) {
                      // OnBoarding View
                    }
                    """
                    )
                    .font(.callout)
                    .monospaced()
                }
            }
            .navigationTitle("Home")
        }
        .launchScreen(config: .init(), showOnBoarding: !isOnBoardingComplete) {
            OnBoardingView()
        }
    }
}

/// OnBoarding View
struct OnBoardingView: View {
    @AppStorage("isOnBoardingCompleted") private var isOnBoardingComplete: Bool = false
    /// Use  Native SwiftUI Dismiss to close the onboarding view!
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        VStack(spacing: 20) {
            Text("Discover your favourite\nApple products")
                .font(.title.bold())
                .multilineTextAlignment(.center)
            
            SignInWithAppleButton { _ in
                
            } onCompletion: { _ in
                dismiss()
                DispatchQueue.main.async {
                    isOnBoardingComplete = true
                }
            }
            .signInWithAppleButtonStyle(.black)
            .frame(height: 48)
            .clipShape(.capsule)
            
            Text("By continuing, you agree to our\nTerms of Service and Privacy Policy")
                .font(.caption)
                .multilineTextAlignment(.center)
                .foregroundStyle(.primary.secondary)
        }
        .padding(.horizontal, 5)
        .padding(15)
        .frame(maxWidth: 400)
    }
}

#Preview {
    ContentView()
}
