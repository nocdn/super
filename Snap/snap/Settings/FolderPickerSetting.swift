//
//  FolderPickerSetting.swift
//  snap
//

import SharedUI
import SwiftUI

struct FolderPickerSetting: View {
    @Binding var folderPath: String
    let mediaName: String

    var body: some View {
        SettingsFolderPickerRow(
            folderPath: $folderPath,
            defaultPath: AppSettings.defaultSaveFolderPath,
            mediaName: mediaName
        )
    }
}
