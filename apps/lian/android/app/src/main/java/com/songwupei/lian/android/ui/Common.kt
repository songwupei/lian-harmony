package com.songwupei.lian.android.ui

import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.RowScope
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.songwupei.lian.android.data.AppFormat

@Composable
fun LianSeal(size: Int = 30) {
    Text(
        "奁",
        fontFamily = FontFamily.Serif,
        fontSize = size.sp,
        fontWeight = FontWeight.Bold,
        color = LocalLianColors.current.accent,
    )
}

@Composable
fun LianPage(
    title: String,
    subtitle: String? = null,
    onBack: (() -> Unit)? = null,
    actions: @Composable RowScope.() -> Unit = {},
    content: @Composable ColumnScope.() -> Unit,
) {
    val colors = LocalLianColors.current
    Column(
        Modifier
            .fillMaxSize()
            .background(colors.ground)
            .statusBarsPadding()
    ) {
        LianTopBar(title, subtitle, onBack, actions)
        Column(
            Modifier
                .weight(1f)
                .fillMaxWidth()
                .navigationBarsPadding(),
            content = content,
        )
    }
}

@Composable
fun LianTopBar(
    title: String,
    subtitle: String? = null,
    onBack: (() -> Unit)? = null,
    actions: @Composable RowScope.() -> Unit = {},
) {
    val colors = LocalLianColors.current
    Row(
        Modifier
            .fillMaxWidth()
            .heightIn(min = 56.dp)
            .padding(start = if (onBack != null) 8.dp else 20.dp, end = 12.dp, top = 8.dp, bottom = 8.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        if (onBack != null) {
            Box(
                Modifier
                    .clip(RoundedCornerShape(26.dp))
                    .clickable(onClick = onBack)
                    .padding(horizontal = 12.dp, vertical = 4.dp)
            ) {
                Text("‹", fontSize = 32.sp, lineHeight = 32.sp, color = colors.ink)
            }
        }
        Column(Modifier.weight(1f)) {
            Text(
                title,
                fontSize = 19.sp,
                fontWeight = FontWeight.SemiBold,
                color = colors.ink,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
            )
            if (subtitle != null) {
                Text(
                    subtitle,
                    fontSize = 11.sp,
                    color = colors.inkMuted,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
            }
        }
        Row(verticalAlignment = Alignment.CenterVertically, content = actions)
    }
}

@Composable
fun FormatBadge(format: AppFormat) {
    val colors = LocalLianColors.current
    val (bg, fg) = when (format) {
        AppFormat.CAPSULE -> colors.badgeNeutral to colors.inkMuted
        AppFormat.BENTO -> colors.giltWash to colors.gilt
        AppFormat.HTML -> colors.accentWash to colors.accent
        AppFormat.BUILTIN -> colors.badgeNeutral to colors.inkMuted
    }
    Box(
        Modifier
            .clip(RoundedCornerShape(3.dp))
            .background(bg)
            .padding(horizontal = 6.dp, vertical = 2.dp)
    ) {
        Text(
            format.label,
            fontSize = 9.sp,
            fontWeight = FontWeight.Bold,
            letterSpacing = 0.6.sp,
            color = fg,
        )
    }
}

@Composable
fun PillButton(
    text: String,
    onClick: () -> Unit,
    filled: Boolean = true,
    modifier: Modifier = Modifier,
) {
    val colors = LocalLianColors.current
    val shape = RoundedCornerShape(26.dp)
    Box(
        modifier
            .clip(shape)
            .then(if (filled) Modifier.background(colors.accent) else Modifier.background(colors.surface))
            .then(if (filled) Modifier else Modifier.border(1.dp, colors.hairline, shape))
            .clickable(onClick = onClick)
            .padding(horizontal = 18.dp, vertical = 10.dp)
    ) {
        Text(
            text,
            fontSize = 13.sp,
            fontWeight = FontWeight.Bold,
            color = if (filled) Color.White else colors.ink,
        )
    }
}

@Composable
fun CardBox(
    modifier: Modifier = Modifier,
    content: @Composable () -> Unit,
) {
    val colors = LocalLianColors.current
    val shape = RoundedCornerShape(8.dp)
    Box(
        modifier
            .fillMaxWidth()
            .clip(shape)
            .background(colors.surface)
            .border(1.dp, colors.hairline, shape)
            .padding(16.dp)
    ) {
        content()
    }
}

@Composable
fun SectionTitle(text: String) {
    Text(
        text,
        fontSize = 11.sp,
        fontWeight = FontWeight.Bold,
        letterSpacing = 1.2.sp,
        color = LocalLianColors.current.inkFaint,
        modifier = Modifier.padding(top = 18.dp, bottom = 8.dp),
    )
}

@Composable
fun SettingRow(
    label: String,
    detail: String? = null,
    onClick: (() -> Unit)? = null,
    trailing: @Composable (() -> Unit)? = null,
) {
    val colors = LocalLianColors.current
    Row(
        Modifier
            .fillMaxWidth()
            .then(if (onClick != null) Modifier.clickable(onClick = onClick) else Modifier)
            .padding(vertical = 12.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Column(Modifier.weight(1f)) {
            Text(label, fontSize = 15.sp, color = colors.ink)
            if (detail != null) {
                Text(detail, fontSize = 11.sp, color = colors.inkMuted, lineHeight = 16.sp)
            }
        }
        Spacer(Modifier.width(12.dp))
        trailing?.invoke()
    }
}

@Composable
fun ActionRow(label: String, danger: Boolean = false, onClick: () -> Unit) {
    val colors = LocalLianColors.current
    Row(
        Modifier
            .fillMaxWidth()
            .clip(RoundedCornerShape(8.dp))
            .clickable(onClick = onClick)
            .padding(horizontal = 12.dp, vertical = 14.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Text(
            label,
            fontSize = 15.sp,
            color = if (danger) colors.accent else colors.ink,
        )
    }
}

@Composable
fun Hairline() {
    Box(
        Modifier
            .fillMaxWidth()
            .height(1.dp)
            .background(LocalLianColors.current.hairline)
    )
}

@Composable
fun SpacerH(height: Int) {
    Spacer(Modifier.height(height.dp))
}
